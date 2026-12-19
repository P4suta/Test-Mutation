use v5.36;
use Test2::V0;
use Digest::SHA  ();
use Encode       ();
use Scalar::Util ();

# A simulated Windows job must never reach the machine's POSIX process operations.
BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::kill    = sub { die "unexpected POSIX signal in a Windows event test\n" };
    *CORE::GLOBAL::waitpid = sub { die "unexpected POSIX wait in a Windows event test\n" };
    *CORE::GLOBAL::fork    = sub { die "unexpected fork in a Windows event test\n" };
    *CORE::GLOBAL::pipe    = sub { die "unexpected POSIX pipe in a Windows event test\n" };
}
use Test::Mutation::Pool;
use Test::Mutation::Pool::Windows;
use lib 't/lib';
use WindowsEvents::Job;
use WindowsEvents::Clock;
use Raised;
use Wrapped;

sub wide_text ($bytes) {
    return Encode::decode( 'UTF-16LE', $bytes );
}

sub exercise ( $execute, @results ) {
    my ( @launch, @wait );
    my $port  = bless {}, 'WindowsEvents::Port';
    my $clock = bless { now => 10, step => 0, counts => [] }, 'WindowsEvents::Clock';
    no warnings qw(once redefine);
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::Windows::_new_port = sub { return $port };
    local *Test::Mutation::Pool::Windows::_environment_strings =
      sub { return Encode::encode( 'UTF-16LE', "PATH=tools;C:\\other\0TM_REMOVE=present\0\0" ) };
    local *Test::Mutation::Pool::Windows::_compare_names = sub ( $first_name, $second_name ) {
        die 'missing Windows name' unless defined $first_name && defined $second_name;
        return wide_text($first_name) =~ tr/a-z/A-Z/r cmp wide_text($second_name) =~ tr/a-z/A-Z/r;
    };
    local *Test::Mutation::Pool::Windows::_wait = sub ( $got, $ms ) {
        die 'wrong completion port' if $got != $port;
        die 'too many waits'        if @wait > 15;
        push @wait, $ms;
        return;
    };
    local *Test::Mutation::Pool::Windows::_launch =
      sub ( $got, $program, $path, $line, $env, $cwd, $witness, $relay, $input ) {
        die 'wrong launch port'       if $got != $port;
        die 'unexpected native input' if defined $input;
        push @launch, [ ( map { wide_text($_) } $program, $path, $line, $env, $cwd ), $witness, $relay ];
        die 'unexpected launch' unless @results;
        my $next = shift @results;
        return ref($next) eq 'CODE' ? $next->() : @$next;
      };
    ## use critic
    local $^O  = 'MSWin32';
    local %ENV = ( PATH => 'tools;C:\other', TM_REMOVE => 'present' );
    my $got = $execute->($clock);
    return { result => $got, launched => \@launch, waits => \@wait, counts => $clock->{counts} };
}

sub job ( $exit, $pending, $out, $err ) {
    return bless { exit => $exit, pending => [ (1) x $pending ], streams => [ $out, $err ] }, 'WindowsEvents::Job';
}

sub task (%more) {
    return {
        command         => [ 'bin/prog.exe', 'a b' ],
        env             => { tm_remove => undef, Added => 'set' },
        cwd             => 'C:\work',
        timeout         => 2,
        output_limit    => 1000,
        stop_on_failure => 0,
        %more,
    };
}

sub run_tasks ( $clock, $done, @tasks ) {
    my ( @got, %work );
    my $count = Test::Mutation::Pool::run(
        jobs  => 2,
        work  => \%work,
        clock => $clock,
        next  => sub { return shift @tasks },
        done  => sub ( $task, $result ) { push @got, $result; $done->( $task, $result ); return },
    );
    return [ $count, \@got, \%work ];
}

subtest 'raw Windows commands need only native launch inputs' => sub {
    my $p = job( 23, 0, [ ["a\0b"], [undef] ], [ ['diagnostic'], [undef] ] );
    my $r = exercise( sub ($clock) { Test::Mutation::Pool::capture( ['bin/tool.exe'], 'C:\\work' ) }, [ $p, 21 ], );
    is $r->{result},
      { exit => 23, signal => 0, timed_out => 0, overflowed => 0, output => "a\0b", errors => 'diagnostic' },
      'a command within the bounds of a capture returns its complete result';
    is $p->{ended}, 1, 'the raw command uses the same job ownership';
};

subtest 'a capture on Windows reports the end of its job at the deadline' => sub {
    my $p    = job( 1, 5, [ [], [undef] ], [ [], [undef] ] );
    my $pool = Wrapped::inner( \*Test::Mutation::Pool::run );
    my $r    = exercise(
        sub ($clock) {
            $clock->{step} = 2;
            no warnings 'redefine';

            # The wrapper gives the capture the simulated clock and a deadline that two waits reach.
            local *Test::Mutation::Pool::run = sub (%options) {
                my $next = $options{next};
                return $pool->(
                    %options,
                    clock => $clock,
                    next  => sub { my $task = $next->() or return; return { %$task, timeout => 2 } },
                );
            };
            return Test::Mutation::Pool::capture( ['bin/tool.exe'], 'C:\\work' );
        },
        [ $p, 21 ],
    );
    is $r->{result}, hash { field timed_out => 1; field overflowed => 0; field exit => 1; etc },
      'the result of the capture reports the timeout';
    ok $p->{ended}, 'the native job received the termination request';
};

subtest 'a capture that ended before the pool looked reports the bytes past its bound' => sub {
    my $spent = job( 0, 0, [ [ 'x' x 11 ], [undef] ], [ [undef] ] );
    my $r     = exercise(
        sub ($clock) {
            run_tasks( $clock, sub { }, task( capture => 1, output_limit => 10 ) );
        },
        [ $spent, 11 ]
    );
    is $r->{result}[1][0],
      hash { field exit => 0; field timed_out => 0; field overflowed => 1; field output => 'x' x 10; etc },
      'the result reports the overflow with the bytes up to the bound';
};

subtest 'kernel readiness feeds complete stdout and stderr to the common pool' => sub {
    my $p = job( 0, 1, [ ['1..'], ["1\nok 1\n"], [undef] ], [ [], ['error'], [undef] ] );
    my $r = exercise(
        sub ($clock) {
            run_tasks( $clock, sub { }, task() );
        },
        [ $p, 21 ]
    );
    my $stdout = "1..1\nok 1\n";
    is $r->{result}, [
        1,
        [
            hash {
                field output => $stdout;
                field errors => 'error';
                field passed => 1;
                field early  => 0;
                field exit   => 0;
                field digest => Digest::SHA::sha256_hex($stdout);
                etc
            }
        ],
        { spawns => 1 },
      ],
      'EOF, pending input, and data are distinct events';
    is $r->{launched},
      [
        [
            "C:\\work\\bin\\prog.exe\0", "C:\\work;C:\\work\\tools;C:\\other\0",
            qq{bin/prog.exe "a b"\0},    "Added=set\0PATH=tools;C:\\other\0\0",
            "C:\\work\0",                0,
            0
        ]
      ],
      'the native call receives the task directory, sorted environment, program, and capture mode';
    is $r->{counts}, [ 3, 3, 3 ],         'each pending stream contributes to the wait set until EOF';
    is $r->{waits}, [ 2000, 2000, 1000 ], 'the completion port waits for the task deadline and then the drain deadline';
    is $p->{ended}, 1, 'the completed root releases its job';
};

subtest 'each failed launch completes independently' => sub {
    my %failures;
    my $r = exercise(
        sub ($clock) {
            run_tasks(
                $clock,
                sub ( $task, $result ) { $failures{ $task->{command}[0] } = $result->{errors} },
                task( command => ['absent.exe'] ),
                task( command => ['denied.exe'] )
            );
        },
        [ undef, 2 ],
        [ undef, 5 ]
    );
    my ( $count, $results, $work ) = $r->{result}->@*;
    is $count,                                2, 'two failed starts occupy distinct slots';
    is [ sort map { $_->{exit} } @$results ], [ 127, 127 ], 'both absent processes failed to start';
    is [ map { $_->{duration} } @$results ],  [ 0,   0 ],   'a launch failure did not run a child';
    is \%failures, { 'absent.exe' => match(qr/Windows error 2\b/), 'denied.exe' => match(qr/Windows error 5\b/) },
      'the missing and inaccessible programs keep their own native errors';
    is $work, { spawns => 2 }, 'both attempts count';
    is $r->{counts}, [1], 'a failed launch opens no streams';
};

subtest 'a child keeps empty values, embedded equals signs, and drive directories' => sub {
    my $r = exercise(
        sub ($clock) {
            no warnings 'redefine';
            local *Test::Mutation::Pool::Windows::_environment_strings =    ## no critic (Variables::ProtectPrivateVars)
              sub {
                return Encode::encode( 'UTF-16LE', "EMPTY=\0PAIR=x=y\0BROKEN\0=C:=C:\\work\0TM_REMOVE=present\0\0" );
              };
            run_tasks( $clock, sub { }, task() );
        },
        [ undef, 2 ]
    );
    my $block = $r->{launched}[0][3];
    unlike $block, qr/TM_REMOVE=/,     'an unset task variable is absent';
    like $block,   qr/EMPTY=\0/,       'a defined empty value survives';
    like $block,   qr/PAIR=x=y\0/,     'equals signs in a value survive';
    like $block,   qr/=C:=C:\\work\0/, 'the per-drive directory survives';
    unlike $block, qr/BROKEN/,         'a record without a separator contributes no variable';
};

subtest 'inherited Windows names retain their spelling when full uppercase mappings collide' => sub {
    my $sharp = "Mixed_\x{df}";
    my $r     = exercise(
        sub ($clock) {
            no warnings 'redefine';
            local *Test::Mutation::Pool::Windows::_environment_strings =    ## no critic (Variables::ProtectPrivateVars)
              sub { return Encode::encode( 'UTF-16LE', "Mixed_SS=double\0$sharp=sharp\0Path=old\0\0" ) };
            run_tasks( $clock, sub { }, task( env => { PATH => 'tools', mixed_ss => 'changed' } ) );
        },
        [ undef, 2 ]
    );
    my $block = $r->{launched}[0][3];
    like $block,   qr/\Q$sharp\E=sharp\0/,  'a distinct inherited name keeps its original spelling';
    like $block,   qr/mixed_ss=changed\0/i, 'the override replaces the matching name';
    unlike $block, qr/=double\0|=old\0/,    'replaced entries occur only once';
    is $r->{launched}[0][1], "C:\\work;C:\\work\\tools\0", 'the replacement PATH supplies the executable search';
};

subtest 'native bytes are decoded before paths and environment blocks are joined' => sub {
    no warnings qw(once redefine);
    local $INC{'Win32.pm'} = __FILE__;
    local *Win32::GetACP = sub { return 65001 };
    my $day = "\x{65e5}";
    my $raw = Encode::encode_utf8($day);
    my $r   = exercise(
        sub ($clock) {
            local *Test::Mutation::Pool::Windows::_environment_strings =    ## no critic (Variables::ProtectPrivateVars)
              sub { return Encode::encode( 'UTF-16LE', "RAW_$day=$day\0\0" ) };
            run_tasks(
                $clock,
                sub { },
                task(
                    command => [ "tools/$raw.exe", $raw, "\x{672c}" ],
                    env     => { "ADD_$raw" => $raw },
                    cwd     => "C:\\$raw"
                )
            );
        },
        [ undef, 2 ]
    );
    my ( $program, $path, $line, $environment, $cwd ) = $r->{launched}[0]->@*;
    is $program, "C:\\$day\\tools\\$day.exe\0",    'the executable path joins decoded components';
    is $cwd,     "C:\\$day\0",                     'the directory keeps its native spelling';
    is $line,    "tools/$day.exe $day \x{672c}\0", 'native and character arguments coexist';
    like $environment, qr/ADD_$day=$day\0/, 'task environment names and values retain their native spelling';
    like $environment, qr/RAW_$day=$day\0/, 'inherited environment names and values retain their native spelling';
};

subtest 'Windows launches never hold a POSIX process identifier' => sub {
    my $p     = job( 0, 0, [], [] );
    my $start = Test::Mutation::Pool->can('_start');
    exercise(
        sub ($clock) {
            my $windows = Test::Mutation::Pool::Windows::selector();
            my $pool    = { windows => $windows, select => $windows, slots => {}, clock => $clock, work => {} };
            $start->( $pool, task() ) for 1 .. 2;
            is scalar keys $pool->{slots}->%*, 2, 'a process and a start failure have distinct result slots';
            is [ grep { exists $_->{pid} } values $pool->{slots}->%* ], [],
              'neither the Windows process nor the launch error can be mistaken for a POSIX child';
            return 1;
        },
        [ $p,    21 ],
        [ undef, 2 ]
    );
};

subtest 'an observation owner lives exactly as long as its native job' => sub {
    my $weak;
    my $exit_code = \&WindowsEvents::Job::exit_code;
    my $terminate = \&WindowsEvents::Job::terminate_job;
    my $drained   = \&WindowsEvents::Job::drained;
    no warnings qw(once redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Witness::native_handle = sub ($directory) {
        my $owner = bless {}, 'WindowsEvents::ObservationOwner';
        $weak = $owner;
        Scalar::Util::weaken($weak);
        return ( $owner, 47 );
    };
    local *Test::Mutation::Witness::release_native_handle = sub ($owner) { return };
    local *WindowsEvents::Job::exit_code                  = sub ($job) {
        ok defined $weak, 'the candidate handle remains registered while the native job can create descendants';
        return $exit_code->($job);
    };
    local *WindowsEvents::Job::terminate_job = sub ($job) {
        ok defined $weak, 'the observation remains owned while the native job closes its descendants';
        return $terminate->($job);
    };
    local *WindowsEvents::Job::drained = sub ($job) {
        ok defined $weak, 'the observation remains owned until the native job holds no process';
        return $drained->($job);
    };
    my $p = job( 0, 0, [ [undef] ], [ [undef] ] );
    $p->{undrained} = 2;
    exercise(
        sub ($clock) {
            run_tasks( $clock, sub { }, task( observation => { directory => 'C:\\work\\tmp\\1', descriptor => 5 } ) );
        },
        [ $p, 21 ]
    );
    ok !defined $weak, 'the completed native job releases its candidate handle';
};

subtest 'a failed native launch releases its observation owner' => sub {
    my $weak;
    no warnings qw(once redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Witness::native_handle = sub ($directory) {
        my $owner = bless {}, 'WindowsEvents::FailedObservationOwner';
        $weak = $owner;
        Scalar::Util::weaken($weak);
        return ( $owner, 47 );
    };
    local *Test::Mutation::Witness::release_native_handle = sub ($owner) { return };
    exercise(
        sub ($clock) {
            run_tasks( $clock, sub { }, task( observation => { directory => 'C:\\work\\tmp\\1', descriptor => 5 } ) );
        },
        sub { ok defined $weak, 'the owner reaches the native launch'; return ( undef, 5 ) }
    );
    ok !defined $weak, 'a launch without a native job leaves no observation owner';
};

subtest 'each observation owner is released exactly once' => sub {
    my ( @owners, @released );
    no warnings qw(once redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Witness::native_handle = sub ($directory) {
        my $owner = bless { directory => $directory }, 'WindowsEvents::RecordedObservationOwner';
        push @owners, $owner;
        return ( $owner, 46 + @owners );
    };
    local *Test::Mutation::Witness::release_native_handle = sub ($owner) {
        push @released, $owner;
        return;
    };
    my $completed = job( 0, 0, [ [undef] ], [ [undef] ] );
    my $launch    = sub ($directory) {
        my $source = task( observation => { directory => $directory, descriptor => 5 } );
        return { $source->%{qw(command cwd env observation)} };
    };
    my $result = exercise(
        sub ($clock) {
            my $selector = Test::Mutation::Pool::Windows::selector();
            my ( $process, $code ) = $selector->spawn( $launch->('C:\\work\\tmp\\completed') )->@*;
            is $code, 21, 'the successful launch returns its native code';
            $selector->release_observation($process);
            $selector->release_observation($process);

            my ( $missing, $failure ) = $selector->spawn( $launch->('C:\\work\\tmp\\failed') )->@*;
            ok !defined $missing, 'the failed launch returns no process';
            is $failure, 5, 'the failed launch returns its native error';
            return $selector->{observations};
        },
        [ $completed, 21 ],
        [ undef,      5 ]
    );
    is $result->{result}, {}, 'the selector retains no released owner';
    is \@released, \@owners, 'successful and failed launches release their exact owner once';
};

subtest 'a failed observation release remains retryable' => sub {
    my $process  = bless {}, 'WindowsEvents::RetryableObservationProcess';
    my $owner    = bless {}, 'WindowsEvents::RetryableObservationOwner';
    my $address  = Scalar::Util::refaddr($process);
    my $selector = bless { observations => { $address => $owner } }, 'Test::Mutation::Pool::Windows';
    my $attempts = 0;
    no warnings qw(once redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Witness::release_native_handle = sub ($given) {
        $attempts++;
        is $given, $owner, 'each release attempt receives the registered owner';
        die "marker cleanup failed\n" if $attempts == 1;
        return;
    };

    like dies { $selector->release_observation($process) }, qr/marker cleanup failed/,
      'the first native release failure reaches the caller';
    is $selector->{observations}{$address}, $owner, 'the failed release retains the owner for retry';
    $selector->release_observation($process);
    ok !exists $selector->{observations}{$address}, 'the successful retry removes the owner';
    $selector->release_observation($process);
    is $attempts, 2, 'a later release performs no duplicate native cleanup';
};

subtest 'a deadline terminates only the active job' => sub {
    my $p    = job( 1, 5, [ [], [undef] ], [ [], [undef] ] );
    my $long = job( 0, 6, [ ["1..1\nok 1\n"], [undef] ], [ [undef] ] );
    my %result;
    my $r = exercise(
        sub ($clock) {
            $clock->{step} = 2;
            run_tasks(
                $clock,
                sub ( $task, $got ) {
                    my $name = $task->{command}[0];
                    $result{$name} = $got;
                    ok !$long->{ended}, 'the second job is still running when the first deadline completes'
                      if $name eq 'short.exe';
                },
                task( command => ['short.exe'] ),
                task( command => ['long.exe'], timeout => 20 )
            );
        },
        [ $p,    11 ],
        [ $long, 12 ]
    );
    is $r->{result}[0], 2, 'both jobs returned a result';
    is $result{'short.exe'}, hash {
        field timed_out  => 1;
        field overflowed => 0;
        field stopped    => 0;
        field passed     => 0;
        field duration   => 4;
        field exit       => 1;
        etc
    }, 'the duration lasts until the turn after the deadline, in which the pool sees the root end';
    ok $p->{ended}, 'the native job received the termination request';
    is $result{'long.exe'}, hash { field passed => 1; field timed_out => 0; field exit => 0; etc },
      'the job with time remaining finishes its own TAP normally';
};

subtest 'pending standard output does not delay standard error' => sub {
    my $p = job( 0, 3, [ [], [], [undef] ], [ ['large'], [undef] ] );
    my $r = exercise(
        sub ($clock) {
            run_tasks( $clock, sub { }, task( output_limit => 3 ) );
        },
        [ $p, 11 ]
    );
    is $r->{result}[1][0]{errors},     'large',     'the ready diagnostic reached the result';
    is $r->{result}[1][0]{overflowed}, 1,           'the diagnostic ended the job before normal exit';
    is $r->{counts},                   [ 3, 3, 2 ], 'the closed error stream leaves the wait set before output closes';
};

subtest 'an already exited root keeps its status when the deadline also arrives' => sub {
    my $p = job( 0, 0, [ ["1..1\nok 1\n"], [undef] ], [ [undef] ] );
    my $r = exercise(
        sub ($clock) {
            $clock->{step} = 2;
            run_tasks( $clock, sub { }, task() );
        },
        [ $p, 11 ]
    );
    is $r->{result}[1][0], hash { field passed => 1; field timed_out => 0; field exit => 0; etc },
      'a completed process takes precedence over elapsed time';
    my $failed = exercise(
        sub ($clock) {
            run_tasks( $clock, sub { }, task() );
        },
        [ job( 37, 0, [ ["1..1\nok 1\n"], [undef] ], [ [undef] ] ), 12 ]
    );
    is $failed->{result}[1][0], hash { field exit => 37; field passed => 0; etc },
      'the native root exit code decides the result even when all assertions passed';
};

# A run on the simulated clock that keeps the seconds of each wait and the moment of its end, even when it fails.
sub timed ( $step, @results ) {
    my ( @seconds, $now );
    my $error = Raised::error(
        sub {
            exercise(
                sub ($clock) {
                    my $wait = $clock->can('wait_for');
                    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
                    local *WindowsEvents::Clock::wait_for = sub ( $timer, $select, $seconds ) {
                        push @seconds, $seconds;
                        my $ready = $wait->( $timer, $select, $seconds );
                        $now = $timer->{now};
                        return $ready;
                    };
                    $clock->{step} = $step;
                    run_tasks( $clock, sub { }, task() );
                },
                @results
            );
        }
    );
    return { error => $error, seconds => \@seconds, now => $now };
}

subtest 'a slot holds its job until the job holds no process' => sub {
    my @events;
    my $first = job( 0, 0, [ ["1..1\nok 1\n"], [undef] ], [ [undef] ] );
    my $next  = job( 0, 0, [ ["1..1\nok 1\n"], [undef] ], [ [undef] ] );
    $first->{undrained} = 3;
    my $r = exercise(
        sub ($clock) {
            $clock->{step} = 0.1;
            my @queue = ( task(), task() );
            return Test::Mutation::Pool::run(
                jobs  => 1,
                clock => $clock,
                next  => sub { shift @queue },
                done  => sub (@) { push @events, [ done => $first->{undrained} ]; return },
            );
        },
        sub { push @events, ['launch'];                        return ( $first, 11 ) },
        sub { push @events, [ launch => $first->{undrained} ]; return ( $next,  12 ) },
    );
    is $r->{result}, 2, 'both tasks complete';
    is \@events, [ ['launch'], [ done => 0 ], [ launch => 0 ], [ done => 0 ] ],
      'the first job holds no process before its result and before the next launch';
    is $first->{terminations}, 1, 'the end of the root terminates the rest of its job once';
};

subtest 'a job that keeps a process past the bound fails the run with a typed error' => sub {
    my $stuck = job( 0, 0, [ ["1..1\nok 1\n"], [undef] ], [ [undef] ] );
    $stuck->{undrained} = 1_000_000;
    my $run = timed( 10, [ $stuck, 11 ] );
    is $run->{error},
      [ 'environment', 'process-wait-failed', match qr/a process of a test outlived the end of its job/ ],
      'the run names the process that outlived its job';
    is $run->{now}, 80, 'the run fails at the turn that reaches 60 seconds after the end of the root';
    is [ $run->{seconds}->@[ 1 .. 5 ] ], [ ( float(0.05) ) x 5 ], 'the pool looks at the job again at its own interval';
};

subtest 'the bound of a job counts from its first termination when the root ends late' => sub {
    my $slow = job( 1, 5, [ [] ], [ [] ] );
    $slow->{deaf}      = 1;
    $slow->{undrained} = 1_000_000;
    my $run = timed( 10, [ $slow, 11 ] );
    is $run->{error},
      [ 'environment', 'process-wait-failed', match qr/a process of a test outlived the end of its job/ ],
      'the run names the process that outlived its job';
    is $run->{now}, 80, 'the run fails 60 seconds after the deadline, though the root ended 50 seconds after it';
};

subtest 'a job that empties waits for its open streams up to the drain deadline' => sub {
    my $quiet = job( 0, 0, [ ["1..1\nok 1\n"] ], [ [] ] );
    $quiet->{undrained} = 1;
    my $run = timed( 0.5, [ $quiet, 11 ] );
    is $run->{error}, undef, 'the run completes';
    is [ $run->{seconds}->@[ 1, 2 ] ], [ float(0.05), float(0.5) ],
      'after the job holds no process, the wait lasts until the drain deadline of the streams';
};

subtest 'a root that outlives the termination of its job fails the run with a typed error' => sub {
    my $deaf = job( 1, 1_000_000, [ [] ], [ [] ] );
    $deaf->{deaf} = 1;
    my $run = timed( 10, [ $deaf, 11 ] );
    is $run->{error},
      [ 'environment', 'process-wait-failed', match qr/the root process of a test outlived the end of its job/ ],
      'the run names the root that outlived its job';
    is $run->{now},           80, 'the run fails at the turn that reaches 60 seconds after the deadline';
    is $run->{seconds}[1],    5,  'after the termination, the turn waits its longest wait for the end of the root';
    is $deaf->{terminations}, 2,  'the deadline and the end of the run each terminate the job';
};

subtest 'the drain deadline releases native handles before starting another task' => sub {
    my $weak;
    my $next_job = sub {
        my $p = job( 0, 0, [ ["1..1\nok 1\n"] ], [ [] ] );
        $weak = $p;
        Scalar::Util::weaken($weak);
        return ( $p, 12 );
    };
    my $r = exercise(
        sub ($clock) {
            $clock->{step} = 1;
            my @queue = ( task(), task() );
            return Test::Mutation::Pool::run(
                jobs  => 1,
                clock => $clock,
                next  => sub { shift @queue },
                done  => sub (@) { ok !defined $weak, 'the completed job was released before its callback'; return }
            );
        },
        $next_job,
        [ job( 0, 0, [ [undef] ], [ [undef] ] ), 13 ]
    );
    is $r->{result}, 2,           'both tasks completed';
    is $r->{counts}, [ 3, 3, 3 ], 'undrained streams leave the set before the second task starts';
};

subtest 'a callback failure releases every remaining native job' => sub {
    my $ready = job( 0, 0, [ [undef] ], [ [undef] ] );
    my $busy  = job( 1, 8, [ [] ],      [ [] ] );
    my $observed;
    like dies {
        exercise(
            sub ($clock) {
                $observed = $clock;
                run_tasks( $clock, sub { die "callback failed\n" }, task(), task() );
            },
            [ $ready, 10 ],
            [ $busy,  20 ]
        )
    }, qr/callback failed/, 'the callback exception reaches the caller';
    is $busy->{ended},               1, 'the other job ended';
    is $observed->{selector}->count, 1, 'the retained selector has released every stream';
};

subtest 'a callback failure releases every observation owner' => sub {
    my ( @owners, @released, @weak );
    no warnings qw(once redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Witness::native_handle = sub ($directory) {
        my $owner = bless {}, 'WindowsEvents::FailedCallbackObservationOwner';
        push @owners, $owner;
        push @weak,   $owner;
        Scalar::Util::weaken( $weak[-1] );
        return ( $owner, 47 + @owners );
    };
    local *Test::Mutation::Witness::release_native_handle = sub ($owner) {
        push @released, $owner;
        return;
    };
    my $ready = job( 0, 0, [ [undef] ], [ [undef] ] );
    my $busy  = job( 1, 8, [ [] ],      [ [] ] );
    like dies {
        exercise(
            sub ($clock) {
                run_tasks(
                    $clock,
                    sub { die "callback failed\n" },
                    task( observation => { directory => 'C:\\work\\tmp\\1', descriptor => 5 } ),
                    task( observation => { directory => 'C:\\work\\tmp\\2', descriptor => 5 } )
                );
            },
            [ $ready, 10 ],
            [ $busy,  20 ]
        );
    }, qr/callback failed/, 'the callback exception reaches the caller';
    is \@released, \@owners, 'exception cleanup releases every exact owner once';
    @owners = @released = ();
    is [ grep { defined } @weak ], [], 'normal completion and exceptional cleanup release both observation owners';
};

subtest 'an interruption polls for completed jobs before ending the turn' => sub {
    my @order;
    my $ready    = job( 0, 0, [ [undef] ], [ [undef] ] );
    my $observed = exercise(
        sub ($clock) {
            my $wait = $clock->can('wait_for');
            no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
            local *WindowsEvents::Clock::wait_for = sub ( $timer, $select, $seconds ) {
                $SIG{TERM}->('TERM');
                return $wait->( $timer, $select, $seconds );
            };
            my $error = dies {
                run_tasks( $clock, sub ( $task, $result ) { push @order, $result->{exit} }, task() )
            };
            isa_ok $error, ['Test::Mutation::Interrupted'];
            push @order, $error->signal if ref $error;
            return 1;
        },
        [ $ready, 10 ]
    );
    is $observed->{waits}, [0], 'the existing interruption never waits for a new kernel event';
    is \@order, [ 0, 'TERM' ],  'the finished job reaches its callback before the interruption reaches the caller';
};

subtest 'a deferred or delivered interruption leaves the native wait intact' => sub {
    my $observed = exercise(
        sub ($clock) {
            my $selector = Test::Mutation::Pool::Windows::selector();
            return Test::Mutation::Signals::watch(
                sub {
                    my $error = dies {
                        Test::Mutation::Signals::deferred(
                            sub { $SIG{TERM}->('TERM'); $selector->can_read(0.25); return 1 } );
                    };
                    isa_ok $error, ['Test::Mutation::Interrupted'];
                    $selector->can_read(0.5);
                    return 1;
                }
            );
        }
    );
    is $observed->{waits}, [ 250, 500 ], 'both protected work and cleanup keep their requested waiting time';
};

subtest 'direct commands preserve status and wait for the root' => sub {
    my $p   = job( 259, 1, [], [] );
    my $run = sub ($clock) { return Test::Mutation::Pool::Windows::run_command( ['p'], 'C:\work' ) };
    my $r   = exercise( $run, [ $p, 9 ] );
    is $r->{result},          [ 259 << 8, 0, q{} ], 'a completed Windows exit code is preserved';
    is $r->{waits},           [1000],               'a running direct command waits';
    is $r->{launched}[0][-1], 1,                    'the command inherits its three standard handles';
    is $p->{ended},           1,                    'the direct command reclaimed its descendants';
    for my $case ( [ 2, 1 ], [ 3, 1 ], [ 5, 0 ] ) {
        is exercise( $run, [ undef, $case->[0] ] )->{result}, [ -1, $case->[1], "Windows error $case->[0]" ],
          'file, directory, and access errors preserve their classification';
    }
};

subtest 'sub-millisecond waits round up and an elapsed deadline does not block' => sub {
    my $r = exercise(
        sub ($clock) {
            my $selector = Test::Mutation::Pool::Windows::selector();
            $selector->can_read(0.0001);
            $selector->can_read(0);
            return $selector->count;
        }
    );
    is $r->{waits},  [ 1, 0 ], 'fractional seconds become whole milliseconds without losing a live deadline';
    is $r->{result}, 1,        'the empty pool still waits for its own completion port';
};

subtest 'each observation stays owned until its native job has completed' => sub {
    my ( $held, @directories );
    no warnings qw(once redefine);
    local *Test::Mutation::Witness::native_handle = sub ($directory) {
        push @directories, $directory;
        my $owner = bless {}, 'WindowsEvents::Observation';
        $held = $owner;
        Scalar::Util::weaken($held);
        return ( $owner, 73 );
    };
    local *Test::Mutation::Witness::release_native_handle = sub ($owner) { return };
    my $p = job( 0, 0, [ [undef] ], [ [undef] ] );
    my $r = exercise(
        sub ($clock) {
            run_tasks( $clock, sub { }, task( observation => { directory => 'C:\work\abc', descriptor => 17 } ) );
        },
        sub { ok $held, 'the observation remains open inside the native call'; return ( $p, 100 ) }
    );
    is \@directories,         ['C:\work\abc'], 'the observation belongs to the requested task directory';
    is $r->{launched}[0][-2], 73,              'the Windows handle reaches the kernel';
    ok !defined $held, 'the parent releases its observation after the job';
};

subtest 'the first native pool loads the XS module once' => sub {
    my @loaded;
    my $load = XSLoader->can('load');
    no warnings qw(once redefine);
    ## no critic (Variables::ProtectPrivateVars, Variables::RequireInitializationForLocalVars)
    local *Test::Mutation::Pool::Windows::_new_port;
    local *XSLoader::load = sub (@arguments) {
        return $load->(@arguments) if $arguments[0] ne 'Test::Mutation';
        push @loaded, [@arguments];
        *Test::Mutation::Pool::Windows::_new_port = sub { return bless {}, 'WindowsEvents::Port' };
        return;
    };
    ## use critic
    Test::Mutation::Pool::Windows::selector();
    Test::Mutation::Pool::Windows::selector();
    is \@loaded, [ [ 'Test::Mutation', $Test::Mutation::Pool::Windows::VERSION ] ],
      'the installed distribution and its version identify the XS boot symbol';
};

subtest 'invalid Windows command arguments raise typed API errors before launch' => sub {
    exercise(
        sub ($clock) {
            my $s       = Test::Mutation::Pool::Windows::selector();
            my @invalid = (
                sub { Test::Mutation::Pool::Windows::selector('extra') },
                sub { $s->can_read(-1) },
                sub { $s->count('extra') },
                sub { Test::Mutation::Pool::Windows::command_line( [ [] ] ) },
            );
            for my $invalid (@invalid) {
                my $err = dies { $invalid->() };
                isa_ok $err, ['Error::TypeTiny'], 'the caller gets a typed exception';
            }
            like dies { $s->spawn( { command => undef, cwd => 'C:\\work', env => {} } ) },
              qr/type constraint "Dict\[command=>ArrayRef\[Str\]/, 'spawn validates the native launch inputs';
            like dies { $s->spawn( { command => ['tool'], cwd => 'C:\\work', env => {}, timeout => 2 } ) },
              qr/does not allow key "timeout"/, 'the scheduler keeps its deadlines out of the native launch record';
            like dies { Test::Mutation::Pool::Windows::run_command( [], [] ) },
              qr/type constraint "Str" [(]in \$_\[1\][)]/,
              'run_command identifies its invalid working directory argument';
            return 1;
        }
    );
};

subtest 'a waiting direct command reaches the caller progress check' => sub {
    my $p    = job( 0, 1, [], [] );
    my $time = 0;
    like dies {
        exercise(
            sub ($clock) {
                Test::Mutation::Event::during(
                    sub { die "cancel from progress callback\n" },
                    sub { Test::Mutation::Pool::Windows::run_command( ['p'], 'C:\work' ) },
                    sub { $time += 20 }
                );
            },
            [ $p, 20 ]
        );
    }, qr/cancel from progress callback/, 'the caller can interrupt while the native process is active';
};

done_testing;

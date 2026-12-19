use v5.36;
use Test2::V0;
use Config       qw(%Config);
use Errno        ();
use File::Temp   ();
use IO::Select   ();
use POSIX        ();
use Scalar::Util ();
use Time::HiRes  ();
use lib 't/lib';
use BoundedProcessCapture qw(capture_owned_process);
use Capability;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'owned process groups require POSIX' );

my $OBSERVES_DESCENDANT_CLEANUP =
     $^O eq 'linux'
  && $Config{ptrsize} == 8
  && $Config{longsize} == 8
  && $Config{intsize} == 4
  && $Config{archname} =~ /\A(?:x86_64|aarch64)-/;

sub run_guardian_test_child ($body) {
    eval { $body->(); 1 } or POSIX::_exit(126);
    return POSIX::_exit(126);
}

sub retry_test_observation_within ( $seconds, $attempt ) {
    my $deadline = Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + $seconds;
    while (1) {
        my $remaining = $deadline - Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() );
        return if $remaining <= 0;
        local $! = 0;
        my @observation = $attempt->($remaining);
        return @observation if @observation;
    }
    return;
}

sub read_test_event_within ( $ready, $handle, $description ) {
    my ($event) = retry_test_observation_within(
        1,
        sub ($remaining) {
            my @readable = $ready->can_read($remaining);
            return if !@readable;
            my $read = sysread $handle, my $event, 1;
            return                        if !defined $read && $! == Errno::EINTR();
            die "read $description: $!\n" if !defined $read;
            return $read ? $event : undef;
        }
    );
    return $event;
}

sub reap_test_child_within ($pid) {
    return retry_test_observation_within(
        1,
        sub ($remaining) {
            my $waited = waitpid $pid, POSIX::WNOHANG();
            return ( $waited, $? )               if $waited == $pid;
            return                               if $waited < 0 && $! == Errno::EINTR();
            die "wait for test child $pid: $!\n" if $waited < 0;
            Time::HiRes::sleep( $remaining < 0.01 ? $remaining : 0.01 );
            return;
        }
    );
}

sub process_has_exited ($pid) {
    die "observe a defined process identifier\n"  if !defined $pid;
    die "observe a positive process identifier\n" if $pid !~ /\A[1-9][0-9]*\z/ || $pid > POSIX::INT_MAX();
    return 1                                      if !CORE::kill 0, $pid;
    return 0                                      if $^O ne 'linux';
    my $opened = open my $status, '<', "/proc/$pid/status";
    return !CORE::kill( 0, $pid ) if !$opened;
    while ( my $line = <$status> ) {
        if ( $line =~ /\AState:\s+Z\b/ ) {
            close $status or die "close process status: $!\n";
            return 1;
        }
    }
    close $status or die "close process status: $!\n";
    return !CORE::kill( 0, $pid );
}

sub process_exits_within ($pid) {
    my $deadline = Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + 1;
    while ( Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) < $deadline ) {
        return 1 if process_has_exited($pid);
        Time::HiRes::sleep(0.01);
    }
    return process_has_exited($pid);
}

sub spawn_test_supervisor ($reap_descendants) {
    pipe my $output, my $output_writer or die "create test output pipe: $!\n";
    pipe my $errors, my $error_writer  or die "create test error pipe: $!\n";
    pipe my $ready,  my $ready_writer  or die "create test ownership pipe: $!\n";
    pipe my $status, my $status_writer or die "create test status pipe: $!\n";
    pipe my $start,  my $start_writer  or die "create test start pipe: $!\n";
    pipe my $stop,   my $stop_writer   or die "create test stop pipe: $!\n";
    my $supervisor;
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::adopt_descendants      = sub { return 1 };     ## no critic (Variables::ProtectPrivateVars)
        local *BoundedProcessCapture::reap_descendants_until = $reap_descendants;    ## no critic (Variables::ProtectPrivateVars)
        local *BoundedProcessCapture::_restore_signals       = sub { return };       ## no critic (Variables::ProtectPrivateVars)
        $supervisor = fork;
        die "fork test supervisor: $!\n" if !defined $supervisor;
        if ( !$supervisor ) {
            run_guardian_test_child(
                sub {
                    BoundedProcessCapture->can('_become_supervisor')->(
                        {
                            arg           => { code => sub { return 0 } },
                            output        => $output,
                            output_writer => $output_writer,
                            errors        => $errors,
                            error_writer  => $error_writer,
                            ready         => $ready,
                            ready_writer  => $ready_writer,
                            status        => $status,
                            status_writer => $status_writer,
                            start         => $start,
                            start_writer  => $start_writer,
                            stop          => $stop,
                            stop_writer   => $stop_writer,
                            signal_mask   => undef,
                        }
                    );
                }
            );
        }
    }
    close $output_writer or die "close test output writer: $!\n";
    close $error_writer  or die "close test error writer: $!\n";
    close $ready_writer  or die "close test ownership writer: $!\n";
    close $status_writer or die "close test status writer: $!\n";
    close $start         or die "close test start reader: $!\n";
    close $stop          or die "close test stop reader: $!\n";
    return {
        pid          => $supervisor,
        output       => $output,
        errors       => $errors,
        ready        => $ready,
        status       => $status,
        start_writer => $start_writer,
        stop_writer  => $stop_writer,
    };
}

my $result = capture_owned_process(
    output_limit => 64,
    timeout      => 2,
    code         => sub {
        print STDOUT "alpha\0omega\n";
        print STDERR "diagnostic\n";
        return 7;
    },
);

is $result,
  {
    exit                       => 7,
    signal                     => 0,
    stdout                     => "alpha\0omega\n",
    stderr                     => "diagnostic\n",
    overflowed                 => 0,
    timed_out                  => 0,
    descendant_cleanup_signals => $OBSERVES_DESCENDANT_CLEANUP ? 0 : undef,
    cleanup_errors             => [],
  },
  'capture preserves bounded binary streams and the child exit status';

subtest 'the supervisor reports descendant cleanup interventions' => sub {
    my $reported;
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::adopt_descendants      = sub { return 1 };    ## no critic (Variables::ProtectPrivateVars)
        local *BoundedProcessCapture::reap_descendants_until = sub { return 2 };    ## no critic (Variables::ProtectPrivateVars)
        $reported = capture_owned_process(
            output_limit => 64,
            timeout      => 1,
            code         => sub { return 0 },
        );
    }
    is $reported->{descendant_cleanup_signals}, 2,
      'the parent distinguishes supervisor cleanup from worker-owned cleanup';
};

subtest 'the supervisor retains custody across a transient descendant cleanup failure' => sub {
    my $reported;
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::adopt_descendants = sub { return 1 };    ## no critic (Variables::ProtectPrivateVars)
        my $attempt = 0;
        local *BoundedProcessCapture::reap_descendants_until = sub {           ## no critic (Variables::ProtectPrivateVars)
            die "observe captured descendants\n" if !$attempt++;
            return 0;
        };
        $reported = capture_owned_process(
            output_limit => 64,
            timeout      => 1,
            code         => sub { return 0 },
        );
    }
    is $reported->{descendant_cleanup_signals}, 0,
      'the guardian publishes verified drainage after retrying the transient failure';
    is $reported->{cleanup_errors}, ['capture descendant observation failed before a successful retry'],
      'the successful retry preserves the first cleanup failure category';
};

subtest 'every descendant cleanup attempt consumes one deadline' => sub {
    my ( @deadlines, $now, $sleeps );
    my $error;
    {
        no warnings 'redefine';
        local $BoundedProcessCapture::CLEANUP_TIMEOUT        = 2;
        local *BoundedProcessCapture::_now                   = sub { return $now++ };    ## no critic (Variables::ProtectPrivateVars)
        local *BoundedProcessCapture::reap_descendants_until = sub {                     ## no critic (Variables::ProtectPrivateVars)
            push @deadlines, $_[0];
            die "observe captured descendants\n";
        };
        local *Time::HiRes::sleep = sub {
            die "cleanup retry escaped deadline\n" if ++$sleeps > 1;
            return;
        };
        $error = dies { BoundedProcessCapture->can('_drain_descendants')->( 1, 'N' ) };
    }
    like $error, qr/capture descendant cleanup deadline expired/,
      'the final failed attempt reaches a terminal deadline error';
    is \@deadlines, [ 2, 2 ], 'every retry receives the original cleanup deadline';
};

subtest 'the supervisor retains custody after its worker loop fails' => sub {
    my $reported;
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::adopt_descendants = sub { return 1 };    ## no critic (Variables::ProtectPrivateVars)
        local *BoundedProcessCapture::_supervise_worker = sub {                ## no critic (Variables::ProtectPrivateVars)
            my ($worker) = @_;
            waitpid $worker, 0;
            die "injected supervisor failure\n";
        };
        local *BoundedProcessCapture::reap_descendants_until = sub { return 3 };    ## no critic (Variables::ProtectPrivateVars)
        $reported = capture_owned_process(
            output_limit => 64,
            timeout      => 1,
            code         => sub { return 0 },
        );
    }
    is $reported->{exit}, 125, 'the failed supervisor loop cannot publish a successful worker status';
    is $reported->{descendant_cleanup_signals}, 3,
      'the guardian drains descendants before publishing the supervisor failure';
    is $reported->{cleanup_errors}, ['capture descendant cleanup failed before a successful retry'],
      'the supervisor failure remains visible in the cleanup result';
};

subtest 'the status record commits worker status and cleanup signals together' => sub {
    pipe my $status, my $writer or die "create partial status pipe: $!\n";
    my $ready          = IO::Select->new($status);
    my $status_started = 0;
    my $state          = { status_bytes => q{}, tree_owned => 1, status_started => sub { $status_started = 1 } };
    syswrite $writer, "0\t2\t" or die "write partial worker status: $!\n";
    is BoundedProcessCapture->can('_capture_status')->( $ready, $status, $state ), 0,
      'a partial record publishes neither value';
    is $state->{status_bytes}, "0\t2\t", 'the partial record remains private';
    is $status_started,        1,        'the trusted writer proves descendant drainage with its first status byte';
    ok !exists $state->{worker_status},              'the partial record publishes no worker status';
    ok !exists $state->{descendant_cleanup_signals}, 'the partial record publishes no cleanup count';
    syswrite $writer, "N\n" or die "finish worker status: $!\n";
    is BoundedProcessCapture->can('_capture_status')->( $ready, $status, $state ), 1,
      'the complete record publishes both values';
    is [ @{$state}{qw(status_bytes worker_status descendant_cleanup_signals descendant_cleanup_retry)} ],
      [ "0\t2\tN\n", 0, 2, 'N' ],
      'the parser preserves the cleanup signal count';
    close $writer or die "close partial status writer: $!\n";
};

subtest 'a worker-only status record cannot claim zero cleanup intervention' => sub {
    pipe my $status, my $writer or die "create incomplete status pipe: $!\n";
    syswrite $writer, "0\n" or die "write incomplete worker status: $!\n";
    close $writer or die "close incomplete status writer: $!\n";
    my $error = dies {
        BoundedProcessCapture->can('_capture_status')
          ->( IO::Select->new($status), $status, { status_bytes => q{}, tree_owned => 1 } );
    };
    like $error, qr/invalid captured worker status/, 'a missing cleanup count fails closed';
    close $status or die "close incomplete status reader: $!\n" if defined fileno $status;
};

subtest 'an unowned status record preserves an unobserved cleanup outcome' => sub {
    pipe my $status, my $writer or die "create unowned status pipe: $!\n";
    syswrite $writer, "0\tU\tN\n" or die "write unowned worker status: $!\n";
    close $writer or die "close unowned status writer: $!\n";
    my $state = { status_bytes => q{}, tree_owned => 0 };
    is BoundedProcessCapture->can('_capture_status')->( IO::Select->new($status), $status, $state ), 1,
      'the unowned status record is complete';
    is $state->{descendant_cleanup_signals}, undef, 'unverified cleanup remains unobserved';
};

subtest 'status records must match the confirmed custody mode' => sub {
    for my $case ( [ 1, "0\tU\tN\n" ], [ 0, "0\t0\tN\n" ], [ 0, "0\tU\tO\n" ] ) {
        my ( $tree_owned, $record ) = @$case;
        pipe my $status, my $writer or die "create mismatched status pipe: $!\n";
        syswrite $writer, $record or die "write mismatched worker status: $!\n";
        close $writer or die "close mismatched status writer: $!\n";
        my $error = dies {
            BoundedProcessCapture->can('_capture_status')
              ->( IO::Select->new($status), $status, { status_bytes => q{}, tree_owned => $tree_owned } );
        };
        like $error, qr/invalid captured worker status/, 'the custody mismatch fails closed';
        close $status or die "close mismatched status reader: $!\n" if defined fileno $status;
    }
};

subtest 'a malformed terminal status cannot leave its supervisor paused' => sub {
    pipe my $output, my $output_writer or die "create malformed output pipe: $!\n";
    pipe my $errors, my $error_writer  or die "create malformed error pipe: $!\n";
    pipe my $status, my $status_writer or die "create malformed status pipe: $!\n";
    pipe my $stop,   my $stop_writer   or die "create malformed stop pipe: $!\n";
    my $supervisor = fork;
    die "fork malformed status supervisor: $!\n" if !defined $supervisor;
    if ( !$supervisor ) {
        my $session = POSIX::setsid();
        POSIX::_exit(126) if !defined $session || $session != $$;
        close $output;
        close $errors;
        close $status;
        close $stop_writer;
        close $output_writer;
        close $error_writer;
        syswrite $status_writer, "0\n" or POSIX::_exit(126);
        close $status_writer or POSIX::_exit(126);
        POSIX::pause() while 1;
    }
    close $output_writer;
    close $error_writer;
    close $status_writer;
    close $stop;
    my $capture = {
        pid            => $supervisor,
        owned          => 1,
        tree_owned     => 1,
        output         => $output,
        errors         => $errors,
        status_pipe    => $status,
        stop_writer    => $stop_writer,
        reaped         => 0,
        stopped        => 0,
        starting       => 0,
        worker_done    => 0,
        cleanup_errors => [],
    };
    my $error;
    {
        local $BoundedProcessCapture::CLEANUP_TIMEOUT = 0.05;
        my $deadline = Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + 1;
        $error = dies {
            BoundedProcessCapture->can('_finish')->(
                $capture,
                {
                    output_limit => 32,
                },
                $deadline
            );
        };
    }
    like $error, qr/invalid captured worker status/, 'the malformed record remains the primary failure';
    ok process_exits_within($supervisor), 'the failed parser cannot leave the trusted supervisor paused';
    is $capture->{reaped}, 1, 'the failed capture consumes the supervisor lifetime token';
    if ( !$capture->{reaped} ) {
        CORE::kill 'KILL', -$supervisor if !process_has_exited($supervisor);
        waitpid $supervisor, 0;
    }
    close $stop_writer or die "close malformed stop writer: $!\n" if defined fileno $stop_writer;
};

subtest 'both streams drain while the child is running' => sub {
    my $chunk = 4096;
    my $count = 64;
    my ( $concurrent, $error );
    {
        local $SIG{ALRM} = sub { die "capture stalled\n" };
        alarm 2;
        $concurrent = eval {
            capture_owned_process(
                output_limit => 2 * $chunk * $count + 1,
                timeout      => 1,
                code         => sub {
                    for ( 1 .. $count ) {
                        syswrite( STDOUT, 'O' x $chunk ) == $chunk or die "write output: $!\n";
                        syswrite( STDERR, 'E' x $chunk ) == $chunk or die "write error: $!\n";
                    }
                    return 0;
                },
            );
        };
        $error = $@;
        alarm 0;
    }
    is $error, q{}, 'the capture does not wait on one full pipe';
    return if !$concurrent;
    is $concurrent->{stdout}, 'O' x ( $chunk * $count ), 'every output chunk is retained in order';
    is $concurrent->{stderr}, 'E' x ( $chunk * $count ), 'every error chunk is retained in order';
};

subtest 'the captured child owns its process group' => sub {
    my $parent_group = getpgrp 0;
    my $owned        = capture_owned_process(
        output_limit => 32,
        timeout      => 1,
        code         => sub {
            print STDOUT getpgrp(0) != $parent_group && getpgrp(0) != $$ ? 'supervised' : 'shared';
            return 0;
        },
    );
    is $owned->{stdout}, 'supervised', 'a private supervisor owns the worker group';
};

subtest 'both streams share one output limit' => sub {
    my $at_limit = capture_owned_process(
        output_limit => 8,
        timeout      => 1,
        code         => sub {
            syswrite STDOUT, 'abcd';
            syswrite STDERR, 'WXYZ';
            return 0;
        },
    );
    is [ $at_limit->@{qw(stdout stderr overflowed)} ], [ 'abcd', 'WXYZ', 0 ], 'the exact limit remains complete';

    my $over = capture_owned_process(
        output_limit => 8,
        timeout      => 1,
        code         => sub {
            syswrite STDOUT, 'abcde';
            syswrite STDERR, 'WXYZ';
            return 0;
        },
    );
    is $over->{overflowed},                                   1, 'one extra byte marks the capture as overflowed';
    is length( $over->{stdout} ) + length( $over->{stderr} ), 8, 'both streams retain no more than one limit';
    ok index( 'abcde', $over->{stdout} ) == 0 && index( 'WXYZ', $over->{stderr} ) == 0,
      'each retained stream is its original prefix';
};

subtest 'overflow requests one stop for the owned group' => sub {
    my @signals;
    my ( $over, $error );
    {
        local $BoundedProcessCapture::DELIVER = sub {
            my ( $signal, $target ) = @_;
            push @signals, [ $signal, $target ];
            return CORE::kill $signal, $target;
        };
        local $SIG{ALRM} = sub { die "overflow capture stalled\n" };
        alarm 2;
        $over = eval {
            capture_owned_process(
                output_limit => 1024,
                timeout      => 1,
                code         => sub {
                    while (1) {
                        syswrite STDERR, 'warning' x 1024;
                    }
                },
            );
        };
        $error = $@;
        alarm 0;
    }
    is $error, q{}, 'overflow returns without waiting for the writer';
    return if !$over;
    is $over->{overflowed},       1,      'the capture reports overflow';
    is length( $over->{stderr} ), 1024,   'the retained diagnostic ends at the limit';
    is scalar @signals,           1,      'only one stop is requested';
    is $signals[0][0],            'KILL', 'overflow requests an unconditional stop';
    cmp_ok $signals[0][1], '<=', -2, 'the stop target is an owned process group';
};

subtest 'overflow stops signal observation before closing control' => sub {
    pipe my $output, my $output_writer or die "create overflow output pipe: $!\n";
    pipe my $errors, my $error_writer  or die "create overflow error pipe: $!\n";
    pipe my $status, my $status_writer or die "create overflow status pipe: $!\n";
    pipe my $stop,   my $stop_writer   or die "create overflow stop pipe: $!\n";
    is syswrite( $output_writer, 'xx' ), 2, 'the fixture exceeds its output limit';
    close $output_writer or die "close overflow output writer: $!\n";
    close $error_writer  or die "close overflow error writer: $!\n";
    close $status_writer or die "close overflow status writer: $!\n";
    my ( $overflow_result, $overflow_error );
    my ( $observations,    $deliveries ) = ( 0, 0 );
    {
        local $SIG{__WARN__} = sub { die @_ };
        $overflow_result = eval {
            BoundedProcessCapture->can('_drain')->(
                $output, $errors, $status,
                {
                    limit      => 1,
                    deadline   => BoundedProcessCapture->can('_now')->() + 1,
                    tree_owned => 0,
                    stop       => sub {
                        close $stop_writer or die "close overflow stop writer: $!\n";
                        return;
                    },
                    complete    => sub { die "overflow cannot complete the worker\n" },
                    signal_when => sub {
                        ++$observations;
                        return 'TERM';
                    },
                    signal_root => sub {
                        ++$deliveries;
                        local $SIG{PIPE} = 'IGNORE';
                        syswrite $stop_writer, "T\n"
                          or die "request overflow worker signal: $!\n";
                        return;
                    },
                    cleanup_errors => [],
                }
            );
        };
        $overflow_error = $@;
    }
    is $overflow_error, q{}, 'the closed control pipe cannot replace the overflow result';
    is $observations,   0,   'signal observation stops when overflow begins cleanup';
    is $deliveries,     0,   'no signal is written after the stop request';
    is $overflow_result && $overflow_result->{overflowed}, 1, 'the capture preserves the primary overflow result';
    close $stop or die "close overflow stop reader: $!\n";
};

subtest 'a completed leader remains the group lifetime token' => sub {
    my $pid = fork;
    die "fork completed child: $!\n" if !defined $pid;
    POSIX::_exit(7)                  if !$pid;
    Time::HiRes::sleep(0.05);

    my @signals;
    local $BoundedProcessCapture::DELIVER = sub {
        push @signals, [@_];
        return 1;
    };
    my $capture = {
        pid            => $pid,
        owned          => 1,
        reaped         => 0,
        stopped        => 0,
        cleanup_errors => [],
    };
    BoundedProcessCapture->can('_stop')->($capture);
    is \@signals,          [ [ 'KILL', -$pid ] ], 'the unreaped identifier still targets the confirmed group';
    is $capture->{reaped}, 0,                     'group cleanup cannot consume the lifetime token';
    is waitpid( $pid, 0 ), $pid,                  'the caller can consume the leader status after group cleanup';
    is $?,                 7 << 8,                'the completed leader status remains available';
};

subtest 'tree containment asks the supervisor to stop descendants before releasing its group' => sub {
    pipe my $request, my $request_writer or die "create cleanup request pipe: $!\n";
    my @signals;
    local $BoundedProcessCapture::DELIVER = sub {
        push @signals, [@_];
        return 1;
    };
    my $capture = {
        pid            => 42,
        owned          => 1,
        tree_owned     => 1,
        reaped         => 0,
        stopped        => 0,
        worker_done    => 0,
        stop_writer    => $request_writer,
        cleanup_errors => [],
    };
    BoundedProcessCapture->can('_stop')->($capture);
    my @readable = IO::Select->new($request)->can_read(0.01);
    my $record   = q{};
    sysread $request, $record, 2 if @readable;
    is $record,   "K\n", 'the first stop request goes through the confirmed supervisor';
    is \@signals, [],    'the parent does not kill the supervisor before it adopts escaped descendants';

    $capture->{descendants_drained} = 1;
    BoundedProcessCapture->can('_stop')->($capture);
    is \@signals, [ [ 'KILL', -42 ] ], 'the completed tree releases its reserved process group';
    close $request        or die "close cleanup request: $!\n";
    close $request_writer or die "close cleanup request writer: $!\n" if defined fileno $request_writer;
};

subtest 'tree containment falls back after a failed supervisor stop request' => sub {
    pipe my $request, my $request_writer or die "create failed cleanup request pipe: $!\n";
    close $request or die "close failed cleanup request reader: $!\n";
    my @signals;
    local $BoundedProcessCapture::DELIVER = sub {
        push @signals, [@_];
        $! = Errno::EPERM();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
    my $capture = {
        pid            => 42,
        owned          => 1,
        tree_owned     => 1,
        reaped         => 0,
        stopped        => 0,
        worker_done    => 0,
        stop_writer    => $request_writer,
        cleanup_errors => [],
    };
    BoundedProcessCapture->can('_stop')->($capture);
    is \@signals, [], 'the failed tree request cannot terminate the guardian before custody is released';
    like $capture->{cleanup_errors}[0], qr/request capture tree stop/, 'the control-channel failure remains visible';
    is scalar $capture->{cleanup_errors}->@*, 1, 'the parent records no unsafe group-stop attempt';
    close $request_writer or die "close failed cleanup request writer: $!\n";
};

subtest 'active custody is released only after a safe guardian reap' => sub {
    my $releasable = BoundedProcessCapture->can('_active_releasable');
    ok !$releasable->( { reaped => 1, tree_owned => 1, descendants_drained => 0 } ),
      'a reaped guardian cannot erase unreleased verified custody';
    ok $releasable->( { reaped => 1, tree_owned => 1, descendants_drained => 1 } ),
      'a drained and reaped guardian releases verified custody';
    ok $releasable->( { reaped => 1, tree_owned => 0, descendants_drained => 0 } ),
      'an unowned capture releases its reaped lifetime token';
    ok !$releasable->( { reaped => 0, tree_owned => 0, descendants_drained => 0 } ),
      'an active supervisor remains registered';
};

subtest 'worker completion retains the supervisor control channel for descendant cleanup' => sub {
    pipe my $control, my $request or die "create supervisor control pipe: $!\n";
    my $worker = fork;
    die "fork supervised worker: $!\n" if !defined $worker;
    if ( !$worker ) {
        close $control;
        close $request;
        POSIX::_exit(0);
    }

    my ( $status, $stopping ) = BoundedProcessCapture->can('_supervise_worker')->( $worker, $control );
    is $status,   0, 'the supervisor retains the completed worker status';
    is $stopping, 0, 'ordinary worker completion is not a stop request';
    ok defined fileno $control, 'the control reader remains owned through descendant cleanup';
    close $control or die "close supervisor control reader: $!\n" if defined fileno $control;
    close $request or die "close supervisor control writer: $!\n";
};

subtest 'an abandoned published status releases its drained supervisor' => sub {
    my $capture = spawn_test_supervisor( sub { return 0 } );
    is syswrite( $capture->{start_writer}, 'G' ), 1, 'the parent releases the supervised worker';
    close $capture->{start_writer} or die "close abandoned start writer: $!\n";
    my @confirmed = IO::Select->new( $capture->{ready} )->can_read(1);
    ok @confirmed, 'the supervisor confirms ownership before publishing status';
    my $ownership = q{};
    sysread $capture->{ready}, $ownership, 32 if @confirmed;
    like $ownership, qr/\A[1-9][0-9]*\t1\n\z/, 'the supervisor owns the drained tree';
    close $capture->{ready} or die "close abandoned ownership reader: $!\n";
    my @published = IO::Select->new( $capture->{status} )->can_read(1);
    ok @published, 'the terminal status becomes readable';
    close $capture->{status} or die "abandon published status: $!\n";
    is syswrite( $capture->{stop_writer}, "K\n" ), 2, 'the parent requests release after abandoning the status';
    close $capture->{stop_writer} or die "close abandoned stop writer: $!\n";
    my ($waited) = reap_test_child_within( $capture->{pid} );
    $waited //= 0;
    is $waited, $capture->{pid}, 'the release request makes the drained supervisor reapable';

    if ( $waited != $capture->{pid} ) {
        CORE::kill 'KILL', $capture->{pid};
        waitpid $capture->{pid}, 0;
    }
    close $capture->{output} or die "close abandoned output reader: $!\n";
    close $capture->{errors} or die "close abandoned error reader: $!\n";
};

subtest 'an expired cleanup consumes terminal control before releasing custody' => sub {
    my ( $capture, $initial_deadline );
    {
        local $BoundedProcessCapture::CLEANUP_TIMEOUT = 0.02;
        $capture = spawn_test_supervisor(
            sub {
                my ($deadline) = @_;
                $initial_deadline //= $deadline;
                die "observe captured descendants\n" if $deadline == $initial_deadline;
                return 0;
            }
        );
    }
    is syswrite( $capture->{start_writer}, 'G' ), 1, 'the parent releases the cleanup-failure worker';
    close $capture->{start_writer} or die "close cleanup-failure start writer: $!\n";
    my @confirmed = IO::Select->new( $capture->{ready} )->can_read(1);
    ok @confirmed, 'the cleanup-failure supervisor confirms tree custody';
    my $ownership = q{};
    sysread $capture->{ready}, $ownership, 32 if @confirmed;
    like $ownership, qr/\A[1-9][0-9]*\t1\n\z/, 'the failed cleanup belongs to a tree custodian';
    close $capture->{ready} or die "close cleanup-failure ownership reader: $!\n";
    my @terminal = IO::Select->new( $capture->{status} )->can_read(1);
    ok @terminal, 'the failed cleanup closes its unpublished status';
    my $status_read = @terminal ? sysread( $capture->{status}, my $terminal_status, 32 ) : undef;
    is $status_read, 0, 'the guardian never claims descendant drainage';
    close $capture->{status} or die "close cleanup-failure status reader: $!\n";
    is syswrite( $capture->{stop_writer}, "K\n" ), 2, 'the parent requests terminal cleanup from the custodian';
    close $capture->{stop_writer} or die "close cleanup-failure stop writer: $!\n";
    my ($waited) = reap_test_child_within( $capture->{pid} );
    $waited //= 0;
    is $waited, $capture->{pid}, 'terminal cleanup makes the custodian reapable without an orphan';

    if ( $waited != $capture->{pid} ) {
        CORE::kill 'KILL', $capture->{pid};
        waitpid $capture->{pid}, 0;
    }
    close $capture->{output} or die "close cleanup-failure output reader: $!\n";
    close $capture->{errors} or die "close cleanup-failure error reader: $!\n";
};

subtest 'forked test child failures terminate before resuming Test2' => sub {
    my $run_child = __PACKAGE__->can('run_guardian_test_child');
    ok $run_child, 'the test harness owns a non-returning child boundary';
    return if !$run_child;

    pipe my $resumed, my $resumed_writer or die "create child-boundary pipe: $!\n";
    my $child = fork;
    die "fork child-boundary fixture: $!\n" if !defined $child;
    if ( !$child ) {
        $run_child->(
            sub {
                close $resumed or die "close child-boundary reader: $!\n";
                die "fixture guardian failure\n";
            }
        );
        syswrite( $resumed_writer, 'R' ) or POSIX::_exit(125);
        POSIX::_exit(127);
    }
    close $resumed_writer or die "close child-boundary writer: $!\n";
    my $waited = waitpid $child, 0;
    my $status = $?;
    my $read   = sysread $resumed, my $event, 1;
    die "read child-boundary event: $!\n" if !defined $read;
    is $waited, $child,   'the parent consumes the failed child lifetime token';
    is $status, 126 << 8, 'the child boundary maps an exception to its reserved failure status';
    is $read,   0,        'the failed child never resumes the surrounding Test2 flow';
    close $resumed or die "close child-boundary reader: $!\n";
};

subtest 'test observations retry EINTR within one monotonic deadline' => sub {
    my $retry = __PACKAGE__->can('retry_test_observation_within');
    ok $retry, 'the test harness provides one bounded observation loop';
    return if !$retry;

    my $attempts = 0;
    my @remaining;
    my ($event) = $retry->(
        1,
        sub ($budget) {
            push @remaining, $budget;
            if ( ++$attempts == 1 ) {
                $! = Errno::EINTR();    ## no critic (Variables::RequireLocalizedPunctuationVars)
                return;
            }
            return 'ready';
        }
    );
    is $attempts, 2,       'an interrupted observation retries inside the original deadline';
    is $event,    'ready', 'the retry returns the completed observation';
    ok !grep( { $_ <= 0 || $_ > 1 } @remaining ), 'every attempt receives the remaining monotonic budget';

    my $expired_attempts = 0;
    my @expired          = $retry->( 0, sub { ++$expired_attempts; return 'late' } );
    is \@expired,         [], 'an expired deadline returns no observation';
    is $expired_attempts, 0,  'an expired deadline starts no operation';
};

subtest 'a failed test supervisor cannot resume its caller flow' => sub {
    pipe my $escaped, my $escaped_writer or die "create supervisor-boundary pipe: $!\n";
    my $caller = $$;
    my $capture;
    my $lived;
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::_become_supervisor = sub { die "fixture supervisor failure\n" };    ## no critic (Variables::ProtectPrivateVars)
        $lived = eval {
            $capture = spawn_test_supervisor( sub { return 0 } );
            1;
        };
    }
    if ( $$ != $caller ) {
        syswrite( $escaped_writer, 'E' ) or POSIX::_exit(124);
        POSIX::_exit(125);
    }
    die $@ if !$lived;
    close $escaped_writer or die "close supervisor-boundary writer: $!\n";
    my $waited = waitpid $capture->{pid}, 0;
    my $status = $?;
    my $read   = sysread $escaped, my $event, 1;
    die "read supervisor-boundary event: $!\n" if !defined $read;
    is $waited, $capture->{pid}, 'the parent consumes the failed supervisor lifetime token';
    is $status, 126 << 8,        'the failed supervisor exits through the child boundary';
    is $read,   0,               'the failed supervisor never resumes the caller flow';
    close $capture->{output}       or die "close supervisor-boundary output reader: $!\n";
    close $capture->{errors}       or die "close supervisor-boundary error reader: $!\n";
    close $capture->{ready}        or die "close supervisor-boundary ownership reader: $!\n";
    close $capture->{status}       or die "close supervisor-boundary status reader: $!\n";
    close $capture->{start_writer} or die "close supervisor-boundary start writer: $!\n";
    close $capture->{stop_writer}  or die "close supervisor-boundary stop writer: $!\n";
    close $escaped                 or die "close supervisor-boundary reader: $!\n";
};

subtest 'terminal custody retries drainage without an external wake' => sub {
    pipe my $status, my $status_writer or die "create retry status pipe: $!\n";
    pipe my $stop,   my $stop_writer   or die "create retry stop pipe: $!\n";
    pipe my $events, my $event_writer  or die "create retry event pipe: $!\n";
    my $attempts = 0;
    my $guardian;
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::_drain_descendants = sub {    ## no critic (Variables::ProtectPrivateVars)
            ++$attempts;
            syswrite( $event_writer, 'D' ) or die "record guardian drain attempt: $!\n";
            die "terminal drain failed\n" if $attempts == 1;
            return ( 0, 'X' );
        };
        $guardian = fork;
        die "fork retry guardian: $!\n" if !defined $guardian;
        if ( !$guardian ) {
            run_guardian_test_child(
                sub {
                    close $status      or die "close retry child status reader: $!\n";
                    close $stop_writer or die "close retry child stop writer: $!\n";
                    close $events      or die "close retry child event reader: $!\n";
                    BoundedProcessCapture->can('_retain_descendant_custody')->( $status_writer, $stop, 1 );
                }
            );
        }
    }
    close $status_writer or die "close retry parent status writer: $!\n";
    close $stop          or die "close retry parent stop reader: $!\n";
    close $event_writer  or die "close retry parent event writer: $!\n";
    my $event_ready = IO::Select->new($events);
    my $next_event  = sub { return read_test_event_within( $event_ready, $events, 'guardian event' ) };
    is $next_event->(), 'D', 'the guardian attempts terminal drainage immediately';
    is $next_event->(), 'D', 'the guardian starts a fresh attempt without an external wake';
    my ( $waited, $guardian_status ) = reap_test_child_within($guardian);
    $waited //= 0;
    is $waited,          $guardian, 'verified drainage releases the guardian lifetime token';
    is $guardian_status, 0,         'the guardian exits only after the successful retry';

    if ( $waited != $guardian ) {
        CORE::kill 'KILL', $guardian;
        waitpid $guardian, 0;
    }
    close $status      or die "close retry parent status reader: $!\n";
    close $stop_writer or die "close retry parent stop writer: $!\n";
    close $events      or die "close retry parent event reader: $!\n";
};

subtest 'terminal custody retries release observation without an external wake' => sub {
    pipe my $status, my $status_writer or die "create release retry status pipe: $!\n";
    pipe my $stop,   my $stop_writer   or die "create release retry stop pipe: $!\n";
    pipe my $events, my $event_writer  or die "create release retry event pipe: $!\n";
    my $await_release = BoundedProcessCapture->can('_await_supervisor_release');
    my $attempts      = 0;
    my $guardian;
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::_await_supervisor_release = sub (@arguments) {    ## no critic (Variables::ProtectPrivateVars)
            ++$attempts;
            syswrite( $event_writer, 'R' ) or die "record guardian release attempt: $!\n";
            die "transient release observation failed\n" if $attempts == 1;
            return $await_release->(@arguments);
        };
        local *BoundedProcessCapture::_drain_descendants = sub {                        ## no critic (Variables::ProtectPrivateVars)
            return ( 0, 'X' );
        };
        $guardian = fork;
        die "fork release retry guardian: $!\n" if !defined $guardian;
        if ( !$guardian ) {
            run_guardian_test_child(
                sub {
                    close $status      or die "close release retry child status reader: $!\n";
                    close $stop_writer or die "close release retry child stop writer: $!\n";
                    close $events      or die "close release retry child event reader: $!\n";
                    BoundedProcessCapture->can('_retain_descendant_custody')->( $status_writer, $stop, 0 );
                }
            );
        }
    }
    close $status_writer or die "close release retry parent status writer: $!\n";
    close $stop          or die "close release retry parent stop reader: $!\n";
    close $event_writer  or die "close release retry parent event writer: $!\n";
    my $event_ready = IO::Select->new($events);
    my $next_event  = sub { return read_test_event_within( $event_ready, $events, 'release retry guardian event' ) };
    is $next_event->(),                 'R', 'the guardian attempts release observation immediately';
    is syswrite( $stop_writer, "K\n" ), 2,   'the parent publishes release after the transient failure';
    close $stop_writer or die "close release retry parent stop writer: $!\n";
    is $next_event->(), 'R', 'the guardian retries release observation without an external wake';
    my ( $waited, $guardian_status ) = reap_test_child_within($guardian);
    $waited //= 0;
    is $waited,          $guardian, 'observed release and drainage make the guardian reapable';
    is $guardian_status, 0,         'the guardian exits only after the successful release retry';

    if ( $waited != $guardian ) {
        CORE::kill 'KILL', $guardian;
        waitpid $guardian, 0;
    }
    close $status or die "close release retry parent status reader: $!\n";
    close $events or die "close release retry parent event reader: $!\n";
};

subtest 'root signals cross the supervisor control channel' => sub {
    pipe my $control, my $request or die "create signal control pipe: $!\n";
    my @direct;
    my $capture = {
        root_pid    => 42,
        owned       => 1,
        worker_done => 0,
        stop_writer => $request,
    };
    {
        local $BoundedProcessCapture::DELIVER = sub { push @direct, [@_]; return 1 };
        BoundedProcessCapture->can('_signal_root')->( $capture, 'TERM' );
    }
    my @readable = IO::Select->new($control)->can_read(0.01);
    my $record   = q{};
    sysread $control, $record, 2 if @readable;
    is $record,  "T\n", 'the signal request is addressed to the owning supervisor';
    is \@direct, [],    'the parent never signals the numeric worker PID';
    close $control or die "close signal control reader: $!\n";
    close $request or die "close signal control writer: $!\n";
};

subtest 'the deadline stops a quiet child' => sub {
    my ( $timed, $error );
    {
        local $SIG{ALRM} = sub { die "timed capture stalled\n" };
        alarm 2;
        $timed = eval {
            capture_owned_process(
                output_limit => 32,
                timeout      => 0.05,
                code         => sub {
                    Time::HiRes::sleep(3);
                    return 0;
                },
            );
        };
        $error = $@;
        alarm 0;
    }
    is $error, q{}, 'the capture observes its own deadline';
    return if !$timed;
    is [ $timed->@{qw(timed_out overflowed signal)} ], [ 1, 0, 9 ], 'timeout stops the child without overflow';
};

subtest 'closing captured streams cannot bypass the deadline' => sub {
    my ( $timed, $error, $elapsed );
    {
        local $SIG{ALRM} = sub { die "closed-stream capture stalled\n" };
        my $started = Time::HiRes::time();
        alarm 2;
        $timed = eval {
            capture_owned_process(
                output_limit => 32,
                timeout      => 0.05,
                code         => sub {
                    close STDOUT or die "close child output: $!\n";
                    close STDERR or die "close child error: $!\n";
                    Time::HiRes::sleep(3);
                    return 0;
                },
            );
        };
        $error   = $@;
        $elapsed = Time::HiRes::time() - $started;
        alarm 0;
    }
    is $error, q{}, 'a child cannot outlive its deadline after closing output';
    return if !$timed;
    is [ $timed->@{qw(timed_out signal)} ], [ 1, 9 ], 'the deadline still stops the closed-stream child';
    cmp_ok $elapsed, '<', 1, 'the capture returns before the child sleep ends';
};

subtest 'a bounded snapshot can request a signal for the exact child' => sub {
    my $signaled = capture_owned_process(
        output_limit => 64,
        timeout      => 2,
        signal_when  => sub {
            my ( $stdout, $stderr ) = @_;
            return $stdout eq "ready\n" && $stderr eq q{} ? 'TERM' : undef;
        },
        code => sub {
            print STDOUT "ready\n";
            Time::HiRes::sleep(3);
            return 0;
        },
    );
    is [ $signaled->@{qw(stdout signal timed_out overflowed)} ],
      [ "ready\n", 15, 0, 0 ],
      'the requested signal ends only the observed child';
};

subtest 'a persistent observation requests one signal until it clears' => sub {
    my @observations = ( 'TERM', 'TERM', undef, 'TERM' );
    my @delivered;
    my $state = {};
    for ( 1 .. @observations ) {
        BoundedProcessCapture->can('_signal_requested')->(
            sub { return shift @observations },
            { stdout => q{}, stderr => q{} },
            sub { push @delivered, $_[0]; return 1 }, $state
        );
    }
    is \@delivered, [ 'TERM', 'TERM' ], 'a cleared observation rearms one later signal';
};

subtest 'signal observation honors its requested interval' => sub {
    no warnings 'redefine';
    local *BoundedProcessCapture::_now = sub { return 100 };    ## no critic (Variables::ProtectPrivateVars)
    my $next_wait = BoundedProcessCapture->can('_next_wait');
    is $next_wait->( { deadline => 101 }, sub { return }, 0.001 ), 0.001,
      'a short observer interval bounds the next wait';
    is $next_wait->( { deadline => 101 }, sub { return }, undef ), 0.02,
      'an unspecified observer interval retains the default wait';
};

subtest 'process capture rejects an invalid signal observation interval before startup' => sub {
    my $not_a_number = scalar POSIX::strtod('NaN');
    my $infinity     = scalar POSIX::strtod('Inf');
    my @invalid      = (
        [ zero                         =>  0 ],
        [ negative                     => -0.001 ],
        [ nonnumeric                   => 'immediate' ],
        [ reference                    => [] ],
        [ 'not a number'               => $not_a_number ],
        [ infinity                     => $infinity ],
        [ 'negative infinity'          => scalar POSIX::strtod('-Inf') ],
        [ 'overflowing numeric string' => '1e9999' ],
        [ 'dual infinity'              => Scalar::Util::dualvar( $infinity,     '1' ) ],
        [ 'dual not a number'          => Scalar::Util::dualvar( $not_a_number, '1' ) ],
    );
    for my $case (@invalid) {
        my ( $label, $interval ) = @$case;
        my @warnings;
        my $starts = 0;
        no warnings 'redefine';
        local *BoundedProcessCapture::_start = sub {    ## no critic (Variables::ProtectPrivateVars)
            ++$starts;
            die "unexpected capture startup\n";
        };
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        like dies {
            capture_owned_process(
                output_limit    => 32,
                timeout         => 1,
                signal_when     => sub { return },
                signal_interval => $interval,
                code            => sub { return 0 },
            );
        }, qr/positive finite signal observation interval/, "$label is rejected before capture startup";
        is \@warnings, [], "$label produces no numeric warning";
        is $starts,    0,  "$label starts no supervisor";
    }
};

subtest 'an observer receives detached output snapshots' => sub {
    my $bytes = { stdout => "ready\n", stderr => "warning\n" };
    my @observed;
    BoundedProcessCapture->can('_signal_requested')->(
        sub {
            @observed = @_;
            $_[0]     = 'changed stdout';
            $_[1]     = 'changed stderr';
            return;
        },
        $bytes,
        sub { die "a snapshot-only observer cannot request delivery\n" },
        {},
    );
    is \@observed, [ "ready\n", "warning\n" ], 'the observer sees both output snapshots';
    is $bytes, { stdout => "ready\n", stderr => "warning\n" }, 'observer aliases cannot mutate captured output';
};

subtest 'bounded snapshots can request later signals for the exact child' => sub {
    my ( $requested_hup, $requested_term ) = ( 0, 0 );
    my $signaled = capture_owned_process(
        output_limit => 64,
        timeout      => 2,
        signal_when  => sub {
            my ( $stdout, $stderr ) = @_;
            if ( !$requested_hup && $stdout eq "ready\n" ) {
                $requested_hup = 1;
                return 'HUP';
            }
            if ( !$requested_term && $stdout eq "ready\ncontinued\n" ) {
                $requested_term = 1;
                return 'TERM';
            }
            return;
        },
        code => sub {
            local $SIG{HUP} = sub { print STDOUT "continued\n" };
            print STDOUT "ready\n";
            Time::HiRes::sleep(0.05) while 1;
            return 0;
        },
    );
    is [ $signaled->@{qw(stdout signal timed_out overflowed)} ],
      [ "ready\ncontinued\n", 15, 0, 0 ],
      'each requested signal reaches only the observed child';
};

subtest 'a capture error still reaps the owned child' => sub {
    my $marker = File::Temp->new;
    my $lived  = eval {
        capture_owned_process(
            output_limit => 64,
            timeout      => 2,
            signal_when  => sub {
                return if !-s $marker->filename;
                die "observer failed\n";
            },
            code => sub {
                open my $record, '>', $marker->filename or die "write child marker: $!\n";
                print {$record} $$ or die "record child: $!\n";
                close $record      or die "close child marker: $!\n";
                Time::HiRes::sleep(3);
                return 0;
            },
        );
        1;
    };
    my $error = $@;
    ok !$lived, 'the observation error leaves the capture';
    like $error, qr/observer failed/, 'the primary error remains visible';
    open my $record, '<', $marker->filename or die "read child marker: $!\n";
    my $pid = readline $record;
    close $record or die "close child marker: $!\n";
    chomp $pid;
    ok process_exits_within($pid), 'the non-parent worker exits within the cleanup bound';
};

subtest 'a failed group stop still has a finite cleanup deadline' => sub {
    my ( $lived, $error, $elapsed, @warnings );
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::adopt_descendants = sub { return 0 };    ## no critic (Variables::ProtectPrivateVars)
        local $BoundedProcessCapture::CLEANUP_TIMEOUT   = 0.05;
        local $BoundedProcessCapture::DELIVER           = sub {
            $! = Errno::EPERM();                                               ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        };
        local $SIG{ALRM} = sub { die "failed stop capture stalled\n" };
        my $started = Time::HiRes::time();
        alarm 2;
        $lived = eval {
            capture_owned_process(
                output_limit => 64,
                timeout      => 0.05,
                code         => sub {
                    Time::HiRes::sleep(3);
                    return 0;
                },
            );
            1;
        };
        $error   = $@;
        $elapsed = Time::HiRes::time() - $started;
        alarm 0;
    }
    ok !$lived, 'the failed stop leaves the capture';
    like $error, qr/stop capture group .* Operation not permitted/, 'the stop failure remains visible';
    like $error, qr/capture cleanup deadline expired/,              'the cleanup deadline remains visible';
    cmp_ok $elapsed, '<', 1, 'cleanup returns before the captured child exits';
    BoundedProcessCapture->can('_cleanup_active')->();
    is [ grep { !/\Acapture cleanup: / } @warnings ], [],
      'the injected stop failure warns only through the cleanup report';
};

subtest 'startup cleanup retries a failed signal delivery' => sub {
    my $calls   = 0;
    my $capture = {
        pid            => 42,
        owned          => 1,
        reaped         => 0,
        stopped        => 0,
        cleanup_errors => [],
    };
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::_startup_target = sub { return -42 };    ## no critic (Variables::ProtectPrivateVars)
        local $BoundedProcessCapture::DELIVER         = sub {
            ++$calls;
            if ( $calls == 1 ) {
                $! = Errno::EPERM();                                           ## no critic (Variables::RequireLocalizedPunctuationVars)
                return 0;
            }
            return 1;
        };
        BoundedProcessCapture->can('_stop_starting')->($capture);
        ok !$capture->{stopped}, 'a failed startup signal remains eligible for cleanup';
        BoundedProcessCapture->can('_stop_starting')->($capture);
    }
    is $calls, 2, 'a later cleanup retries the exact startup target';
    ok $capture->{stopped}, 'a successful startup signal completes cleanup';
};

subtest 'an observer failure cannot bypass the cleanup deadline' => sub {
    my ( $lived, $error, $elapsed, @warnings );
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    {
        local $BoundedProcessCapture::CLEANUP_TIMEOUT = 0.05;
        local $BoundedProcessCapture::DELIVER         = sub {
            $! = Errno::EPERM();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        };
        local $SIG{ALRM} = sub { die "observer cleanup stalled\n" };
        my $started = Time::HiRes::time();
        alarm 2;
        $lived = eval {
            capture_owned_process(
                output_limit => 64,
                timeout      => 3,
                signal_when  => sub { die "observer failed\n" },
                code         => sub {
                    Time::HiRes::sleep(3);
                    return 0;
                },
            );
            1;
        };
        $error   = $@;
        $elapsed = Time::HiRes::time() - $started;
        alarm 0;
    }
    ok !$lived, 'the observer failure leaves the capture';
    like $error, qr/observer failed/, 'the observer failure remains primary';
    cmp_ok $elapsed, '<', 1, 'exception cleanup returns before the child exits';
    BoundedProcessCapture->can('_cleanup_active')->();
    is [ grep { !/\Acapture cleanup: / } @warnings ], [],
      'the injected stop failure warns only through the cleanup report';
};

subtest 'output cleanup and supervisor reap share one deadline' => sub {
    my $reap_deadline;
    my $capture = {
        pid            => 2,
        owned          => 1,
        reaped         => 0,
        stopped        => 1,
        worker_status  => 0,
        cleanup_errors => [],
        output         => undef,
        errors         => undef,
        status_pipe    => undef,
    };
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::_drain = sub {    ## no critic (Variables::ProtectPrivateVars)
            my ( undef, undef, undef, $control ) = @_;
            $control->{cleanup_deadline} = 41;
            return {
                stdout          => q{},
                stderr          => q{},
                overflowed      => 0,
                timed_out       => 0,
                cleanup_expired => 0,
            };
        };
        local *BoundedProcessCapture::_now        = sub { return 100 };    ## no critic (Variables::ProtectPrivateVars)
        local *BoundedProcessCapture::_reap_until = sub {                  ## no critic (Variables::ProtectPrivateVars)
            my ( $active, $deadline ) = @_;
            $reap_deadline = $deadline;
            $active->{reaped} = 1;
            return 0;
        };
        BoundedProcessCapture->can('_finish')->( $capture, { output_limit => 64 }, 101 );
    }
    is $reap_deadline, 41, 'reap receives the original output cleanup deadline';
};

subtest 'END cleanup has one finite deadline for every active child' => sub {
    my $start    = BoundedProcessCapture->can('_start');
    my $deadline = BoundedProcessCapture->can('_now')->() + 3;
    my $capture  = $start->(
        {
            output_limit => 64,
            timeout      => 3,
            code         => sub {
                Time::HiRes::sleep(3);
                return 0;
            },
        },
        $deadline
    );
    my ( $elapsed, @warnings );
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    {
        local $BoundedProcessCapture::CLEANUP_TIMEOUT = 0.05;
        local $BoundedProcessCapture::DELIVER         = sub {
            $! = Errno::EPERM();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        };
        local $SIG{ALRM} = sub { die "END cleanup stalled\n" };
        my $started = Time::HiRes::time();
        alarm 2;
        BoundedProcessCapture->can('_cleanup_active')->();
        $elapsed = Time::HiRes::time() - $started;
        alarm 0;
    }
    cmp_ok $elapsed, '<', 1, 'active cleanup returns before an unresponsive child exits';
    BoundedProcessCapture->can('_cleanup_active')->();
    if ( CORE::kill 0, $capture->{pid} ) {
        CORE::kill 'KILL', -$capture->{pid};
        waitpid $capture->{pid}, 0;
    }
    is [ grep { !/\Acapture cleanup: / } @warnings ], [],
      'the injected stop failure warns only through the cleanup report';
};

subtest 'the ownership handshake shares the capture deadline' => sub {
    my ( $lived, $error, $elapsed );
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::_become_supervisor = sub {    ## no critic (Variables::ProtectPrivateVars)
            Time::HiRes::sleep(3);
            POSIX::_exit(0);
        };
        local $BoundedProcessCapture::CLEANUP_TIMEOUT = 0.05;
        local $SIG{ALRM} = sub { die "ownership handshake stalled\n" };
        my $started = Time::HiRes::time();
        alarm 2;
        $lived = eval {
            capture_owned_process(
                output_limit => 64,
                timeout      => 0.05,
                code         => sub { return 0 },
            );
            1;
        };
        $error   = $@;
        $elapsed = Time::HiRes::time() - $started;
        alarm 0;
    }
    ok !$lived, 'an unconfirmed supervisor leaves the capture';
    like $error, qr/capture ownership deadline expired/, 'the startup failure names its deadline';
    cmp_ok $elapsed, '<', 1, 'startup returns before the unconfirmed supervisor exits';
};

subtest 'startup and output share one capture deadline' => sub {
    my $confirm = BoundedProcessCapture->can('_confirm_owned');
    my ( $timed, $error );
    {
        no warnings 'redefine';
        local *BoundedProcessCapture::_confirm_owned = sub (@arguments) {    ## no critic (Variables::ProtectPrivateVars)
            Time::HiRes::sleep(0.12);
            return $confirm->(@arguments);
        };
        local $SIG{ALRM} = sub { die "shared capture deadline stalled\n" };
        alarm 2;
        $timed = eval {
            capture_owned_process(
                output_limit => 64,
                timeout      => 0.2,
                code         => sub {
                    Time::HiRes::sleep(0.12);
                    return 0;
                },
            );
        };
        $error = $@;
        alarm 0;
    }
    is $error, q{}, 'the shared deadline returns a result';
    return if !$timed;
    is $timed->{timed_out}, 1, 'startup time reduces the output-capture budget';
};

subtest 'captured code cannot run before ownership confirmation returns' => sub {
    my $marker = File::Temp->new;
    my $lived  = eval {
        no warnings 'redefine';
        local *BoundedProcessCapture::_confirm_owned = sub {    ## no critic (Variables::ProtectPrivateVars)
            Time::HiRes::sleep(0.2);
            die "confirmation failed\n";
        };
        capture_owned_process(
            output_limit => 64,
            timeout      => 1,
            code         => sub {
                open my $record, '>', $marker->filename or die "write premature marker: $!\n";
                print {$record} $$ or die "record premature child: $!\n";
                close $record      or die "close premature marker: $!\n";
                return 0;
            },
        );
        1;
    };
    ok !$lived, 'the failed confirmation leaves the capture';
    like $@, qr/confirmation failed/, 'the confirmation error remains visible';
    ok !-s $marker->filename, 'captured code stayed behind the ownership barrier';
};

subtest 'a startup error stops and reaps the forked child' => sub {
    for my $after_handshake ( 0, 1 ) {
        my $marker     = File::Temp->new;
        my $confirm    = BoundedProcessCapture->can('_confirm_owned');
        my $supervisor = 0;
        my $worker     = 0;
        my $lived      = eval {
            no warnings 'redefine';
            local *BoundedProcessCapture::_confirm_owned = sub (@arguments) {    ## no critic (Variables::ProtectPrivateVars)
                $supervisor = $arguments[1]{pid};
                $confirm->(@arguments) if $after_handshake;
                $worker = $arguments[1]{root_pid} || 0;
                die "startup probe failed\n";
            };
            capture_owned_process(
                output_limit => 64,
                timeout      => 2,
                code         => sub {
                    open my $record, '>', $marker->filename or die "write startup marker: $!\n";
                    print {$record} $$ or die "record startup child: $!\n";
                    close $record      or die "close startup marker: $!\n";
                    Time::HiRes::sleep(3);
                    return 0;
                },
            );
            1;
        };
        my $error = $@;
        ok !$lived, 'the startup error leaves the capture';
        like $error, qr/startup probe failed/, 'the startup error remains visible';
        ok !-s $marker->filename,                     'the startup error never releases captured code';
        ok process_exits_within($supervisor),         'the startup error reaps the supervisor lifetime token';
        ok !$worker || process_exits_within($worker), 'the startup error also ends the blocked worker';
    }
};

done_testing;

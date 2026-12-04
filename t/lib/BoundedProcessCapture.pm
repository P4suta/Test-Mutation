package BoundedProcessCapture;
use strict;
use warnings;
use Errno ();
use Exporter 'import';
use File::Spec              ();
use IO::Handle              ();
use IO::Select              ();
use POSIX                   ();
use Scalar::Util            ();
use Time::HiRes             ();
use BoundedLinuxProcessTree qw(adopt_descendants reap_descendants_until);

our @EXPORT_OK       = qw(capture_owned_process);
our $DELIVER         = sub { return CORE::kill $_[0], $_[1] };
our $CLEANUP_TIMEOUT = 1;
my %SIGNAL_RECORD = ( HUP => "H\n", INT => "I\n", QUIT => "Q\n", PIPE => "P\n", TERM => "T\n" );
my %RECORD_SIGNAL = reverse %SIGNAL_RECORD;
my %SIGNAL        = map { $_ => 1 } keys %SIGNAL_RECORD;
my %ACTIVE;

sub _valid_signal_interval {
    my ($interval) = @_;
    return 0 if ref $interval || !Scalar::Util::looks_like_number($interval);
    my $number = 0 + $interval;
    return 0 if "$number" =~ /\A[+-]?(?:inf(?:inity)?|nan)\z/i;
    return $number > 0 ? 1 : 0;
}

sub _now {
    return Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() );
}

sub _block_signals {
    my $blocked = POSIX::SigSet->new;
    defined $blocked->fillset or die "fill capture signal mask: $!\n";
    my $previous = POSIX::SigSet->new;
    defined POSIX::sigprocmask( POSIX::SIG_BLOCK(), $blocked, $previous )
      or die "block capture signals: $!\n";
    return $previous;
}

sub _restore_signals {
    my ($previous) = @_;
    defined POSIX::sigprocmask( POSIX::SIG_SETMASK(), $previous )
      or die "restore capture signals: $!\n";
    return;
}

sub _restore_start_signals {
    my ($capture) = @_;
    return if !defined $capture->{signal_mask};
    _restore_signals( $capture->{signal_mask} );
    delete $capture->{signal_mask};
    return;
}

sub _owned_child_target {
    my ( $pid, $ready, $reaped ) = @_;
    return if !defined $pid || !$ready || $reaped || $pid < 2 || $pid > POSIX::INT_MAX();
    return $pid;
}

sub _owned_group_target {
    my ( $pid, $ready, $reaped ) = @_;
    return if !defined $pid || !$ready || $reaped || $pid < 2 || $pid > POSIX::INT_MAX();
    return -$pid;
}

sub _confirm_owned {
    my ( $ready, $capture, $deadline ) = @_;
    my $select = IO::Select->new($ready);
    my $record = q{};
    while (1) {
        my $remaining = $deadline - _now();
        die "capture ownership deadline expired\n" if $remaining <= 0;
        my @readable = $select->can_read($remaining);
        next                                       if !@readable && _now() < $deadline;
        die "capture ownership deadline expired\n" if !@readable;
        my $read = sysread $ready, my $chunk, 32;
        next                               if !defined $read && $! == Errno::EINTR();
        die "read capture ownership: $!\n" if !defined $read;
        last                               if !$read;
        $record .= $chunk;
        die "invalid capture ownership handshake\n" if length($record) > 32;
        next if $record !~ /\n\z/;
        my ( $worker, $tree_owned ) = $record =~ /\A([1-9][0-9]*)\t([01])\n\z/;
        die "invalid capture ownership handshake\n"
          if !defined $worker || $worker > POSIX::INT_MAX() || !defined $tree_owned;
        $capture->{owned}      = 1;
        $capture->{root_pid}   = 0 + $worker;
        $capture->{tree_owned} = 0 + $tree_owned;
        last;
    }
    close $ready or die "close capture ownership: $!\n";
    return $capture->{owned};
}

sub _capture_read {
    my ( $ready, $handle, $state ) = @_;
    my $read = sysread $handle, my $chunk, 65_536;
    return 0                                 if !defined $read && $! == Errno::EINTR();
    die "read captured process output: $!\n" if !defined $read;
    if ( !$read ) {
        $ready->remove($handle);
        close $handle or die "close captured process output: $!\n";
        return 0;
    }
    my $kept = length($chunk) < $state->{remaining} ? length($chunk) : $state->{remaining};
    $state->{bytes}{ $state->{stream}{ fileno($handle) } } .= substr $chunk, 0, $kept if $kept;
    $state->{remaining} -= $kept;
    return length($chunk) > $kept ? 1 : 0;
}

sub _decode_status_record {
    my ( $record, $tree_owned ) = @_;
    my ( $status, $cleanup, $retry ) = $record =~ /\A([0-9]+)\t(U|[0-9]+)\t([DNORSX])\n\z/;
    die "invalid captured worker status\n"
      if !defined $status
      || $status > POSIX::INT_MAX()
      || !defined $cleanup
      || !defined $retry
      || ( $tree_owned  && ( $cleanup eq 'U' || $cleanup > POSIX::INT_MAX() ) )
      || ( !$tree_owned && ( $cleanup ne 'U' || $retry ne 'N' ) );
    return ( 0 + $status, $cleanup eq 'U' ? undef : 0 + $cleanup, $retry );
}

sub _capture_status {
    my ( $ready, $handle, $state ) = @_;
    my $read = sysread $handle, my $chunk, 32;
    return 0                                if !defined $read && $! == Errno::EINTR();
    die "read captured worker status: $!\n" if !defined $read;
    if ($read) {
        $state->{status_bytes} .= $chunk;
        my $started = delete $state->{status_started};
        $started->()                           if $started;
        die "invalid captured worker status\n" if length( $state->{status_bytes} ) > 32;
        return 0                               if $state->{status_bytes} !~ /\n\z/;
        ( $state->{worker_status}, $state->{descendant_cleanup_signals}, $state->{descendant_cleanup_retry} ) =
          _decode_status_record( $state->{status_bytes}, $state->{tree_owned} );
    }
    my $complete = defined $state->{worker_status};
    die "invalid captured worker status\n"
      if !$read && !$complete && ( length( $state->{status_bytes} ) || $state->{tree_owned} );
    $ready->remove($handle);
    close $handle or die "close captured worker status: $!\n";
    return $complete ? 1 : 0;
}

sub _signal_requested {
    my ( $observe, $bytes, $deliver, $state ) = @_;
    my ( $stdout, $stderr ) = @{$bytes}{qw(stdout stderr)};
    my $signal = $observe->( $stdout, $stderr );
    if ( !defined $signal ) {
        delete $state->{requested_signal};
        return 0;
    }
    die "invalid capture signal $signal\n" if !$SIGNAL{$signal};
    return 0 if defined $state->{requested_signal} && $state->{requested_signal} eq $signal;
    $state->{requested_signal} = $signal;
    $deliver->($signal);
    return 1;
}

sub _begin_cleanup {
    my ( $state, $control ) = @_;
    $control->{stop}->();
    $control->{cleanup_deadline} = _now() + $CLEANUP_TIMEOUT if !defined $control->{cleanup_deadline};
    $state->{cleanup_deadline}   = $control->{cleanup_deadline};
    return;
}

sub _expire_cleanup {
    my ( $ready, $state, $control ) = @_;
    return 0 if !defined $state->{cleanup_deadline} || $state->{cleanup_deadline} > _now();
    for my $handle ( $ready->handles ) {
        $ready->remove($handle);
        push @{ $control->{cleanup_errors} }, "close expired capture output: $!" if !close $handle;
    }
    $state->{cleanup_expired} = 1;
    return 1;
}

sub _next_wait {
    my ( $state, $signal_when, $signal_interval ) = @_;
    my $next     = defined $state->{cleanup_deadline} ? $state->{cleanup_deadline} : $state->{deadline};
    my $wait     = defined $next                      ? $next - _now()             : undef;
    my $interval = defined $signal_interval           ? $signal_interval           : 0.02;
    $wait = $interval if defined $signal_when && ( !defined $wait || $wait > $interval );
    return $wait;
}

sub _drain_handle {
    my ( $ready, $handle, $state, $control ) = @_;
    if ( fileno($handle) == $state->{status_handle} ) {
        if ( _capture_status( $ready, $handle, $state ) ) {
            $control->{complete}
              ->( $state->{worker_status}, $state->{descendant_cleanup_signals}, $state->{descendant_cleanup_retry} );
            _begin_cleanup( $state, $control );
        }
        return;
    }
    return if !_capture_read( $ready, $handle, $state ) || $state->{overflowed};
    $state->{overflowed} = 1;
    _begin_cleanup( $state, $control );
    return;
}

sub _drain {
    my ( $output, $errors, $status, $control ) = @_;
    my $ready = IO::Select->new( $output, $errors, $status );
    my $state = {
        stream         => { fileno($output) => 'stdout', fileno($errors) => 'stderr' },
        status_handle  => fileno($status),
        status_bytes   => q{},
        status_started => $control->{status_started},
        tree_owned     => $control->{tree_owned},
        bytes          => { stdout => q{}, stderr => q{} },
        remaining      => $control->{limit},
        overflowed     => 0,
        timed_out      => 0,
        deadline       => $control->{deadline},
    };
    my $signal_when = $control->{signal_when};

    while ( $ready->count ) {
        last if _expire_cleanup( $ready, $state, $control );
        my $wait = _next_wait( $state, $signal_when, $control->{signal_interval} );
        if ( defined $wait && $wait <= 0 ) {
            $state->{timed_out} = 1;
            $state->{deadline}  = undef;
            _begin_cleanup( $state, $control );
            next;
        }
        my @readable = defined $wait ? $ready->can_read($wait) : $ready->can_read;
        _drain_handle( $ready, $_, $state, $control ) for @readable;
        _signal_requested( $signal_when, $state->{bytes}, $control->{signal_root}, $state )
          if defined $signal_when && !defined $state->{cleanup_deadline};
    }
    $state->{bytes}{overflowed}                 = $state->{overflowed};
    $state->{bytes}{timed_out}                  = $state->{timed_out};
    $state->{bytes}{cleanup_expired}            = $state->{cleanup_expired} ? 1 : 0;
    $state->{bytes}{worker_status}              = $state->{worker_status};
    $state->{bytes}{descendant_cleanup_signals} = $state->{descendant_cleanup_signals};
    return $state->{bytes};
}

sub _cleanup_retry_code {
    my ($error) = @_;
    return 'D' if $error =~ /cleanup deadline expired/;
    return 'O' if $error =~ /observe captured descendants/;
    return 'R' if $error =~ /reap captured descendant/;
    return 'S' if $error =~ /stop captured descendant/;
    return 'X';
}

sub _drain_descendants {
    my ( $tree_owned, $retry ) = @_;
    $retry = 'N' if !defined $retry;
    return ( undef, 'N' ) if !$tree_owned;
    my $signals  = 0;
    my $deadline = _now() + $CLEANUP_TIMEOUT;
    while (1) {
        my $drained = eval {
            $signals = reap_descendants_until( $deadline, \$signals );
            1;
        };
        return ( $signals, $retry )                         if $drained;
        $retry = _cleanup_retry_code($@)                    if $retry eq 'N';
        die "capture descendant cleanup deadline expired\n" if _now() >= $deadline;
        Time::HiRes::sleep(0.005);
    }
    return;
}

sub _write_record {
    my ( $handle, $record ) = @_;
    while ( length $record ) {
        my $written = syswrite $handle, $record;
        next     if !defined $written && $! == Errno::EINTR();
        return 0 if !defined $written || !$written;
        substr $record, 0, $written, q{};
    }
    return 1;
}

sub _await_supervisor_release {
    my ($stop) = @_;
    while (1) {
        my $read = sysread $stop, my $record, 2;
        next                                    if !defined $read && $! == Errno::EINTR();
        die "read capture stop request: $!\n"   if !defined $read;
        return                                  if !$read || $record eq "K\n";
        die "invalid capture control request\n" if !defined $RECORD_SIGNAL{$record};
    }
    return;
}

sub _retain_descendant_custody {
    my ( $status_writer, $stop, $release_requested ) = @_;
    close $status_writer;
    if ( !$release_requested ) {
        my $released = 0;
        while ( !$released ) {
            $released = eval { _await_supervisor_release($stop); 1 };
            Time::HiRes::sleep(0.005) if !$released;
        }
    }
    while (1) {
        my $drained = eval { _drain_descendants( 1, 'X' ); 1 };
        last if $drained;
        Time::HiRes::sleep(0.005);
    }
    POSIX::_exit(0);
    return;
}

sub _complete_descendant_cleanup {
    my ( $tree_owned, $retry, $status_writer, $stop, $release_requested ) = @_;
    my ( $signals, $cleanup_retry );
    my $drained = eval {
        ( $signals, $cleanup_retry ) = _drain_descendants( $tree_owned, $retry );
        1;
    };
    POSIX::_exit(125)                                                       if !$drained && !$tree_owned;
    _retain_descendant_custody( $status_writer, $stop, $release_requested ) if !$drained;
    return ( $signals, $cleanup_retry );
}

sub _become_worker {
    my ($child) = @_;
    close $child->{ready_writer};
    close $child->{status_writer};
    close $child->{stop};
    close $child->{output};
    close $child->{errors};
    my ( $started, $record );
    do { $started = sysread $child->{start}, $record, 1 } while !defined $started && $! == Errno::EINTR();
    POSIX::_exit(125) if !$started || $record ne 'G';
    close $child->{start} or POSIX::_exit(125);
    open STDIN,  '<',  File::Spec->devnull     or POSIX::_exit(125);
    open STDOUT, '>&', $child->{output_writer} or POSIX::_exit(125);
    open STDERR, '>&', $child->{error_writer}  or POSIX::_exit(125);
    close $child->{output_writer};
    close $child->{error_writer};
    eval { _restore_signals( $child->{signal_mask} ); 1 } or POSIX::_exit(125);
    binmode STDOUT;
    binmode STDERR;
    STDOUT->autoflush(1);
    STDERR->autoflush(1);
    my $status = eval { $child->{arg}{code}->() };

    if ($@) {
        print STDERR $@;
        POSIX::_exit(125);
    }
    POSIX::_exit( defined $status ? $status : 125 );
    return;
}

sub _become_supervisor {
    my ($child) = @_;
    my $session = POSIX::setsid();
    POSIX::_exit(125) if !defined $session || $session != $$ || getpgrp(0) != $$;
    my $tree_owned = adopt_descendants();
    close $child->{start_writer};
    close $child->{stop_writer};
    close $child->{ready};
    close $child->{output};
    close $child->{errors};
    close $child->{status};
    my $worker = fork;
    POSIX::_exit(125)      if !defined $worker;
    _become_worker($child) if !$worker;
    close $child->{start} or CORE::kill 'KILL', -$$;
    close $child->{output_writer};
    close $child->{error_writer};
    _write_record( $child->{ready_writer}, "$worker\t$tree_owned\n" ) or CORE::kill 'KILL', -$$;
    close $child->{ready_writer} or CORE::kill 'KILL', -$$;
    eval { _restore_signals( $child->{signal_mask} ); 1 } or CORE::kill 'KILL', -$$;
    my ( $status, $stopping );
    my $supervised = eval {
        ( $status, $stopping ) = _supervise_worker( $worker, $child->{stop} );
        1;
    };
    CORE::kill 'KILL', -$$ if !$supervised && !$tree_owned;
    $status   = 125 << 8 if !$supervised;
    $stopping = 0        if !$supervised;
    my ( $descendant_cleanup_signals, $cleanup_retry ) = _complete_descendant_cleanup(
        $tree_owned,
        $supervised ? 'N' : 'X',
        $child->{status_writer},
        $child->{stop}, $stopping
    );
    local $SIG{PIPE} = 'IGNORE';
    my $cleanup_record = defined $descendant_cleanup_signals ? $descendant_cleanup_signals : 'U';
    _write_record( $child->{status_writer}, "$status\t$cleanup_record\t$cleanup_retry\n" ) or POSIX::_exit(125);
    close $child->{status_writer}                                                          or POSIX::_exit(125);

    if ( !$stopping ) {
        my $released = eval { _await_supervisor_release( $child->{stop} ); 1 };
        POSIX::_exit(125) if !$released;
    }
    POSIX::_exit(0);
    return;
}

sub _supervise_worker {
    my ( $pid, $stop ) = @_;
    my $events         = IO::Select->new($stop);
    my $stopping       = 0;
    my $kill_requested = 0;
    while (1) {
        my $waited = waitpid $pid, POSIX::WNOHANG();
        if ( $waited == $pid ) {
            return ( $?, $stopping );
        }
        next                               if $waited < 0 && $! == Errno::EINTR();
        die "wait for capture child: $!\n" if $waited < 0;
        my @ready = $events->can_read(0.01);
        next if !@ready;
        my $read = sysread $stop, my $record, 2;
        next                                  if !defined $read && $! == Errno::EINTR();
        die "read capture stop request: $!\n" if !defined $read;
        my $signal = !$read || $record eq "K\n" ? 'KILL' : $RECORD_SIGNAL{$record};
        die "invalid capture control request\n" if !defined $signal;

        if ( $signal eq 'KILL' ) {
            $stopping = 1;
            next if $kill_requested++;
        }
        local $! = 0;
        my $sent = CORE::kill $signal, $pid;
        die "signal captured worker $pid with $signal: $!\n" if !$sent && $! != Errno::ESRCH();
    }
    return;
}

sub _wait_child_until {
    my ( $pid, $deadline ) = @_;
    while (1) {
        my $waited = waitpid $pid, POSIX::WNOHANG();
        return $? if $waited == $pid;
        my $interrupted = $waited < 0 && $! == Errno::EINTR();
        die "wait for capture child: $!\n" if $waited < 0 && !$interrupted;
        my $remaining = $deadline - _now();
        die "capture cleanup deadline expired\n" if $remaining <= 0;
        next                                     if $interrupted;
        Time::HiRes::sleep( $remaining < 0.01 ? $remaining : 0.01 );
    }
    return;
}

sub _reap_until {
    my ( $capture, $deadline ) = @_;
    return $capture->{supervisor_status} if $capture->{reaped};
    my $status = _wait_child_until( $capture->{pid}, $deadline );
    $capture->{supervisor_status} = $status;
    $capture->{reaped}            = 1;
    return $status;
}

sub _active_releasable {
    my ($capture) = @_;
    return $capture->{reaped} && ( !$capture->{tree_owned} || $capture->{descendants_drained} );
}

sub _close_capture {
    my ( $cleanup, @handles ) = @_;
    for my $handle (@handles) {
        next if !defined fileno $handle;
        push @{$cleanup}, "close captured process output: $!" if !close $handle;
    }
    return;
}

sub _startup_target {
    my ( $capture, $deadline ) = @_;
    return if !_observe_child( $capture, $deadline );
    my $owned = $capture->{owned};
    if ( !$owned ) {
        my $group = eval { getpgrp $capture->{pid} };
        $owned = 1 if defined $group && $group == $capture->{pid};
    }
    return $owned
      ? _owned_group_target( $capture->{pid}, $owned, $capture->{reaped} )
      : _owned_child_target( $capture->{pid}, 1, $capture->{reaped} );
}

sub _stop_starting {
    my ( $capture, $deadline ) = @_;
    return if $capture->{stopped};
    my $target = _startup_target( $capture, $deadline );
    return if !defined $target;
    local $! = 0;
    my $sent = $DELIVER->( 'KILL', $target );
    $capture->{stopped} = 1 if $sent || $! == Errno::ESRCH();
    push @{ $capture->{cleanup_errors} }, "stop starting capture $target: $!" if !$sent && $! != Errno::ESRCH();
    return;
}

sub _abort_start {
    my ( $capture, $primary, @handles ) = @_;
    my $deadline = _now() + $CLEANUP_TIMEOUT;
    eval { _restore_start_signals($capture); 1 }
      or push @{ $capture->{cleanup_errors} }, "restore failed capture startup: $@";
    eval { _stop_starting( $capture, $deadline ); 1 }
      or push @{ $capture->{cleanup_errors} }, "stop failed capture startup: $@";
    _close_capture( $capture->{cleanup_errors}, @handles );
    if ( !$capture->{reaped} ) {
        my $waited = eval { _reap_until( $capture, $deadline ); 1 };
        push @{ $capture->{cleanup_errors} }, $@ if !$waited;
    }
    delete $ACTIVE{ $capture->{pid} } if _active_releasable($capture);
    warn "capture cleanup: $_\n" for @{ $capture->{cleanup_errors} };
    die $primary;    ## no critic (ErrorHandling::RequireCarping)
}

sub _start {
    my ( $arg, $deadline ) = @_;
    pipe my $output, my $output_writer or die "create output pipe: $!\n";
    pipe my $errors, my $error_writer  or die "create error pipe: $!\n";
    pipe my $ready,  my $ready_writer  or die "create ownership pipe: $!\n";
    pipe my $status, my $status_writer or die "create worker status pipe: $!\n";
    pipe my $start,  my $start_writer  or die "create worker start pipe: $!\n";
    pipe my $stop,   my $stop_writer   or die "create worker stop pipe: $!\n";
    my $previous = _block_signals();
    my $pid      = fork;

    if ( !defined $pid ) {
        my $error = $!;
        _restore_signals($previous);
        die "fork capture child: $error\n";
    }
    if ( !$pid ) {
        _become_supervisor(
            {
                arg           => $arg,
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
                signal_mask   => $previous,
            }
        );
    }

    my $capture = {
        pid             => $pid,
        owned           => 0,
        output          => $output,
        errors          => $errors,
        status_pipe     => $status,
        reaped          => 0,
        stopped         => 0,
        starting        => 1,
        stop_writer     => $stop_writer,
        signal_mask     => $previous,
        startup_handles =>
          [ $ready, $ready_writer, $output_writer, $error_writer, $status_writer, $start, $start_writer, $stop ],
        cleanup_errors => [],
    };
    $ACTIVE{$pid} = { owner => $$, capture => $capture };
    my $started = eval {
        _restore_start_signals($capture);
        close $ready_writer or die "close ownership writer: $!\n";
        _confirm_owned( $ready, $capture, $deadline )
          or die "capture ownership was not confirmed\n";
        close $stop                         or die "close worker stop reader: $!\n";
        close $start                        or die "close worker start reader: $!\n";
        _write_record( $start_writer, 'G' ) or die "release captured worker: $!\n";
        close $start_writer                 or die "close worker start writer: $!\n";
        close $output_writer                or die "close output writer: $!\n";
        close $error_writer                 or die "close error writer: $!\n";
        close $status_writer                or die "close worker status writer: $!\n";
        binmode $output;
        binmode $errors;
        binmode $status;
        $capture->{starting} = 0;
        delete $capture->{startup_handles};
        1;
    };
    _abort_start(
        $capture, $@,            $ready, $ready_writer, $output_writer, $error_writer, $status_writer,
        $start,   $start_writer, $stop,  $stop_writer,  $output,        $errors,       $status
    ) if !$started;
    return $capture;
}

sub _observe_child {
    my ( $capture, $deadline ) = @_;
    return 0 if $capture->{reaped};
    while (1) {
        my $waited = waitpid $capture->{pid}, POSIX::WNOHANG();
        return 1 if !$waited;
        if ( $waited == $capture->{pid} ) {
            $capture->{supervisor_status} = $?;
            $capture->{reaped}            = 1;
            return 0;
        }
        if ( $waited < 0 && $! == Errno::EINTR() ) {
            if ( $deadline - _now() <= 0 ) {
                push @{ $capture->{cleanup_errors} }, 'capture cleanup deadline expired';
                return 1;
            }
            next;
        }
        push @{ $capture->{cleanup_errors} }, "observe capture child: $!";
        return 0;
    }
    return;
}

sub _stop {
    my ($capture) = @_;
    return if $capture->{stopped};
    if ( $capture->{tree_owned} && !$capture->{descendants_drained} ) {
        if ( !$capture->{stop_requested} ) {
            local $SIG{PIPE} = 'IGNORE';
            if ( _write_record( $capture->{stop_writer}, "K\n" ) ) {
                $capture->{stop_requested} = 1;
            }
            else {
                push @{ $capture->{cleanup_errors} }, "request capture tree stop: $!";
            }
        }
        return;
    }
    my $target = _owned_group_target( @{$capture}{qw(pid owned reaped)} );
    return if !defined $target;
    local $! = 0;
    my $sent = $DELIVER->( 'KILL', $target );
    $capture->{stopped} = 1 if $sent || $! == Errno::ESRCH();
    push @{ $capture->{cleanup_errors} }, "stop capture group $target: $!" if !$sent && $! != Errno::ESRCH();
    if ( $capture->{stopped} && defined $capture->{stop_writer} && defined fileno $capture->{stop_writer} ) {
        close $capture->{stop_writer}
          or push @{ $capture->{cleanup_errors} }, "close capture stop request: $!";
    }
    return;
}

sub _signal_root {
    my ( $capture, $signal ) = @_;
    return if !$capture->{owned} || $capture->{worker_done};
    my $record = $SIGNAL_RECORD{$signal};
    die "invalid capture signal $signal\n" if !defined $record;
    local $SIG{PIPE} = 'IGNORE';
    _write_record( $capture->{stop_writer}, $record )
      or die "request capture worker signal $signal: $!\n";
    return 1;
}

sub _finish {
    my ( $capture, $arg, $deadline ) = @_;
    my ( $bytes, $primary );
    my $control = {
        limit      => $arg->{output_limit},
        deadline   => $deadline,
        tree_owned => $capture->{tree_owned},
        stop       => sub { _stop($capture) },
        complete   => sub {
            ( $capture->{worker_status}, $capture->{descendant_cleanup_signals}, $capture->{descendant_cleanup_retry} )
              = @_;
            $capture->{worker_done} = 1;
        },
        status_started  => sub { $capture->{descendants_drained} = 1 },
        signal_when     => $arg->{signal_when},
        signal_interval => $arg->{signal_interval},
        signal_root     => sub { _signal_root( $capture, @_ ) },
        cleanup_errors  => $capture->{cleanup_errors},
    };
    my $drained = eval {
        $bytes = _drain( @{$capture}{qw(output errors status_pipe)}, $control );
        1;
    };
    $primary = $@ if !$drained;
    my $cleanup_deadline = $control->{cleanup_deadline};
    $cleanup_deadline = _now() + $CLEANUP_TIMEOUT if !defined $cleanup_deadline;
    if ( !$drained ) {
        eval { _stop($capture); 1 } or push @{ $capture->{cleanup_errors} }, "stop failed capture: $@";
        _close_capture( $capture->{cleanup_errors}, @{$capture}{qw(output errors status_pipe)} );
    }
    my $cleanup_expired = $drained && $bytes->{cleanup_expired};
    push @{ $capture->{cleanup_errors} }, 'capture cleanup deadline expired' if $cleanup_expired;
    my $supervisor_status = $capture->{supervisor_status};
    if ( !$capture->{reaped} && !$cleanup_expired ) {
        my $waited = eval { $supervisor_status = _reap_until( $capture, $cleanup_deadline ); 1 };
        push @{ $capture->{cleanup_errors} }, $@ if !$waited;
    }
    if ( !$drained ) {
        warn "capture cleanup: $_\n" for @{ $capture->{cleanup_errors} };
        die $primary;    ## no critic (ErrorHandling::RequireCarping)
    }
    if ( $capture->{tree_owned} && !defined $capture->{worker_status} ) {
        push @{ $capture->{cleanup_errors} }, 'missing captured worker status';
        die join( "\n", @{ $capture->{cleanup_errors} } ) . "\n";
    }
    my %retry_error = (
        D => 'capture descendant cleanup deadline expired before a successful retry',
        O => 'capture descendant observation failed before a successful retry',
        R => 'capture descendant reap failed before a successful retry',
        S => 'capture descendant stop failed before a successful retry',
        X => 'capture descendant cleanup failed before a successful retry',
    );
    push @{ $capture->{cleanup_errors} }, $retry_error{ $capture->{descendant_cleanup_retry} }
      if defined $capture->{descendant_cleanup_retry} && $capture->{descendant_cleanup_retry} ne 'N';
    my $status = defined $capture->{worker_status} ? $capture->{worker_status} : $supervisor_status;
    die join( "\n", @{ $capture->{cleanup_errors} } ) . "\n" if !defined $status;
    return {
        exit                       => $status >> 8,
        signal                     => $status & 127,
        stdout                     => $bytes->{stdout},
        stderr                     => $bytes->{stderr},
        overflowed                 => $bytes->{overflowed},
        timed_out                  => $bytes->{timed_out},
        descendant_cleanup_signals => $capture->{descendant_cleanup_signals},
        cleanup_errors             => $capture->{cleanup_errors},
    };
}

sub capture_owned_process {
    my (%arg) = @_;
    die "capture code is required\n"            if ref $arg{code} ne 'CODE';
    die "a positive output limit is required\n" if !$arg{output_limit} || $arg{output_limit} <= 0;
    die "a positive timeout is required\n"      if !$arg{timeout}      || $arg{timeout} <= 0;
    die "signal_when must be code\n"            if defined $arg{signal_when} && ref $arg{signal_when} ne 'CODE';
    die "a positive finite signal observation interval is required\n"
      if defined $arg{signal_interval} && !_valid_signal_interval( $arg{signal_interval} );
    my $deadline = _now() + $arg{timeout};
    my $capture  = _start( \%arg, $deadline );
    my ( $result, $error );
    my $finished = eval {
        $result = _finish( $capture, \%arg, $deadline );
        1;
    };
    $error = $@                       if !$finished;
    delete $ACTIVE{ $capture->{pid} } if _active_releasable($capture);
    die $error                        if !$finished;                     ## no critic (ErrorHandling::RequireCarping)
    return $result;
}

sub _cleanup_active {
    my $deadline = _now() + $CLEANUP_TIMEOUT;
    my @active;
    for my $pid ( sort { $a <=> $b } keys %ACTIVE ) {
        my $active = $ACTIVE{$pid};
        next if $active->{owner} != $$;
        my $capture = $active->{capture};
        push @active, [ $pid, $capture ];
        my $stop = $capture->{starting} ? \&_stop_starting : \&_stop;
        eval { _restore_start_signals($capture); 1 }
          or push @{ $capture->{cleanup_errors} }, "restore interrupted capture: $@";
        eval { $stop->( $capture, $deadline ); 1 }
          or push @{ $capture->{cleanup_errors} }, "stop interrupted capture: $@";
        my @startup = $capture->{startup_handles} ? @{ $capture->{startup_handles} } : ();
        _close_capture( $capture->{cleanup_errors}, @startup, @{$capture}{qw(output errors status_pipe stop_writer)} );
    }

    for my $active (@active) {
        my ( $pid, $capture ) = @{$active};
        if ( !$capture->{reaped} ) {
            my $waited = eval { _reap_until( $capture, $deadline ); 1 };
            push @{ $capture->{cleanup_errors} }, $@ if !$waited;
        }
        warn "capture cleanup: $_\n" for @{ $capture->{cleanup_errors} };
        delete $ACTIVE{$pid} if _active_releasable($capture);
    }
    return;
}

END {
    my $status = $?;
    _cleanup_active();
    $? = $status;    ## no critic (Variables::RequireLocalizedPunctuationVars)
}

1;

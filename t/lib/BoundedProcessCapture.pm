package BoundedProcessCapture;
use strict;
use warnings;
use Errno ();
use Exporter 'import';
use File::Spec  ();
use IO::Handle  ();
use IO::Select  ();
use POSIX       ();
use Time::HiRes ();

our @EXPORT_OK       = qw(capture_owned_process);
our $DELIVER         = sub { return CORE::kill $_[0], $_[1] };
our $CLEANUP_TIMEOUT = 1;
my %SIGNAL = map { $_ => 1 } qw(HUP INT QUIT PIPE TERM);
my %ACTIVE;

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
    return if !$ready || $reaped || $pid < 2 || $pid > POSIX::INT_MAX();
    return $pid;
}

sub _owned_group_target {
    my ( $pid, $ready, $reaped ) = @_;
    return if !$ready || $reaped || $pid < 2 || $pid > POSIX::INT_MAX();
    return -$pid;
}

sub _confirm_owned {
    my ( $ready, $capture ) = @_;
    while (1) {
        my $read = sysread $ready, my $byte, 1;
        next                               if !defined $read && $! == Errno::EINTR();
        die "read capture ownership: $!\n" if !defined $read;
        my $owned = $read == 1 && $byte eq q{.} ? 1 : 0;
        $capture->{owned} = 1 if $owned;
        close $ready or die "close capture ownership: $!\n";
        return $owned;
    }
    return;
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

sub _signal_requested {
    my ( $observe, $bytes, $deliver ) = @_;
    my $signal = $observe->( @{$bytes}{qw(stdout stderr)} );
    return 0                               if !defined $signal;
    die "invalid capture signal $signal\n" if !$SIGNAL{$signal};
    $deliver->($signal);
    return 1;
}

sub _drain {
    my ( $output, $errors, $control ) = @_;
    my $ready = IO::Select->new( $output, $errors );
    my $state = {
        stream    => { fileno($output) => 'stdout', fileno($errors) => 'stderr' },
        bytes     => { stdout          => q{},      stderr          => q{} },
        remaining => $control->{limit},
    };
    my $overflowed = 0;
    my $timed_out  = 0;
    my $deadline   = _now() + $control->{timeout};
    my $cleanup_deadline;
    my $signal_when = $control->{signal_when};

    while ( $ready->count ) {
        my $now = _now();
        if ( defined $cleanup_deadline && $cleanup_deadline <= $now ) {
            for my $handle ( $ready->handles ) {
                $ready->remove($handle);
                push @{ $control->{cleanup_errors} }, "close expired capture output: $!" if !close $handle;
            }
            $state->{cleanup_expired} = 1;
            last;
        }
        my $next = defined $cleanup_deadline ? $cleanup_deadline : $deadline;
        my $wait = defined $next             ? $next - $now      : undef;
        if ( defined $wait && $wait <= 0 ) {
            $timed_out = 1;
            $deadline  = undef;
            $control->{stop}->();
            $cleanup_deadline = _now() + $CLEANUP_TIMEOUT;
            next;
        }
        $wait = 0.02 if defined $signal_when && ( !defined $wait || $wait > 0.02 );
        my @readable = defined $wait ? $ready->can_read($wait) : $ready->can_read;
        for my $handle (@readable) {
            if ( _capture_read( $ready, $handle, $state ) && !$overflowed ) {
                $overflowed = 1;
                $control->{stop}->();
                $cleanup_deadline = _now() + $CLEANUP_TIMEOUT;
            }
        }
        _signal_requested( $signal_when, $state->{bytes}, $control->{signal_root} ) if defined $signal_when;
    }
    $state->{bytes}{overflowed}      = $overflowed;
    $state->{bytes}{timed_out}       = $timed_out;
    $state->{bytes}{cleanup_expired} = $state->{cleanup_expired} ? 1 : 0;
    return $state->{bytes};
}

sub _become_child {
    my ($child) = @_;
    my $session = POSIX::setsid();
    POSIX::_exit(125) if !defined $session || $session != $$ || getpgrp(0) != $$;
    close $child->{ready};
    syswrite( $child->{ready_writer}, q{.} ) == 1 or POSIX::_exit(125);
    close $child->{ready_writer}                  or POSIX::_exit(125);
    close $child->{output};
    close $child->{errors};
    open STDIN,  '<',  File::Spec->devnull     or POSIX::_exit(125);
    open STDOUT, '>&', $child->{output_writer} or POSIX::_exit(125);
    open STDERR, '>&', $child->{error_writer}  or POSIX::_exit(125);
    close $child->{output_writer};
    close $child->{error_writer};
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

sub _wait_child {
    my ($pid) = @_;
    while (1) {
        my $waited = waitpid $pid, 0;
        return $? if $waited == $pid;
        next      if $waited < 0 && $! == Errno::EINTR();
        die "wait for capture child: $!\n";
    }
    return;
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
    my ($capture) = @_;
    return if !_observe_child($capture);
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
    my ($capture) = @_;
    return if $capture->{stopped};
    my $target = _startup_target($capture);
    return if !defined $target;
    my $sent = $DELIVER->( 'KILL', $target );
    $capture->{stopped} = 1;
    push @{ $capture->{cleanup_errors} }, "stop starting capture $target: $!" if !$sent && $! != Errno::ESRCH();
    return;
}

sub _abort_start {
    my ( $capture, $primary, @handles ) = @_;
    eval { _restore_start_signals($capture); 1 }
      or push @{ $capture->{cleanup_errors} }, "restore failed capture startup: $@";
    eval { _stop_starting($capture); 1 }
      or push @{ $capture->{cleanup_errors} }, "stop failed capture startup: $@";
    _close_capture( $capture->{cleanup_errors}, @handles );
    if ( !$capture->{reaped} ) {
        my $waited = eval {
            $capture->{status} = _wait_child( $capture->{pid} );
            $capture->{reaped} = 1;
            1;
        };
        push @{ $capture->{cleanup_errors} }, $@ if !$waited;
    }
    delete $ACTIVE{ $capture->{pid} } if $capture->{reaped};
    warn "capture cleanup: $_\n" for @{ $capture->{cleanup_errors} };
    die $primary;    ## no critic (ErrorHandling::RequireCarping)
}

sub _start {
    my ($arg) = @_;
    pipe my $output, my $output_writer or die "create output pipe: $!\n";
    pipe my $errors, my $error_writer  or die "create error pipe: $!\n";
    pipe my $ready,  my $ready_writer  or die "create ownership pipe: $!\n";
    my $previous = _block_signals();
    my $pid      = fork;
    if ( !defined $pid ) {
        my $error = $!;
        _restore_signals($previous);
        die "fork capture child: $error\n";
    }
    if ( !$pid ) {
        eval { _restore_signals($previous); 1 } or POSIX::_exit(125);
        _become_child(
            {
                arg           => $arg,
                output        => $output,
                output_writer => $output_writer,
                errors        => $errors,
                error_writer  => $error_writer,
                ready         => $ready,
                ready_writer  => $ready_writer,
            }
        );
    }

    my $capture = {
        pid             => $pid,
        owned           => 0,
        output          => $output,
        errors          => $errors,
        reaped          => 0,
        stopped         => 0,
        starting        => 1,
        signal_mask     => $previous,
        startup_handles => [ $ready, $ready_writer, $output_writer, $error_writer ],
        cleanup_errors  => [],
    };
    $ACTIVE{$pid} = { owner => $$, capture => $capture };
    my $started = eval {
        _restore_start_signals($capture);
        close $ready_writer or die "close ownership writer: $!\n";
        _confirm_owned( $ready, $capture );
        close $output_writer or die "close output writer: $!\n";
        close $error_writer  or die "close error writer: $!\n";
        binmode $output;
        binmode $errors;
        $capture->{starting} = 0;
        delete $capture->{startup_handles};
        1;
    };
    _abort_start( $capture, $@, $ready, $ready_writer, $output_writer, $error_writer, $output, $errors ) if !$started;
    return $capture;
}

sub _observe_child {
    my ($capture) = @_;
    return 0 if $capture->{reaped};
    while (1) {
        my $waited = waitpid $capture->{pid}, POSIX::WNOHANG();
        return 1 if !$waited;
        if ( $waited == $capture->{pid} ) {
            $capture->{status} = $?;
            $capture->{reaped} = 1;
            return 0;
        }
        next if $waited < 0 && $! == Errno::EINTR();
        push @{ $capture->{cleanup_errors} }, "observe capture child: $!";
        return 0;
    }
    return;
}

sub _stop {
    my ($capture) = @_;
    return if $capture->{stopped};
    my $target = _owned_group_target( @{$capture}{qw(pid owned reaped)} );
    return if !defined $target;
    local $! = 0;
    my $sent = $DELIVER->( 'KILL', $target );
    $capture->{stopped} = 1 if $sent || $! == Errno::ESRCH();
    push @{ $capture->{cleanup_errors} }, "stop capture group $target: $!" if !$sent && $! != Errno::ESRCH();
    return;
}

sub _signal_root {
    my ( $capture, $signal ) = @_;
    my $target = _owned_child_target( @{$capture}{qw(pid owned reaped)} );
    return if !defined $target;
    $DELIVER->( $signal, $target );
    return;
}

sub _finish {
    my ( $capture, $arg ) = @_;
    my ( $bytes, $primary );
    my $drained = eval {
        $bytes = _drain(
            @{$capture}{qw(output errors)},
            {
                limit          => $arg->{output_limit},
                timeout        => $arg->{timeout},
                stop           => sub { _stop($capture) },
                signal_when    => $arg->{signal_when},
                signal_root    => sub { _signal_root( $capture, @_ ) },
                cleanup_errors => $capture->{cleanup_errors},
            }
        );
        1;
    };
    $primary = $@ if !$drained;
    if ( !$drained ) {
        eval { _stop($capture); 1 } or push @{ $capture->{cleanup_errors} }, "stop failed capture: $@";
        _close_capture( $capture->{cleanup_errors}, @{$capture}{qw(output errors)} );
    }
    my $cleanup_expired = $drained && $bytes->{cleanup_expired};
    push @{ $capture->{cleanup_errors} }, 'capture cleanup deadline expired' if $cleanup_expired;
    my $status = $capture->{status};
    if ( !$capture->{reaped} && !$cleanup_expired ) {
        my $waited = eval {
            $status = _wait_child( $capture->{pid} );
            $capture->{reaped} = 1;
            1;
        };
        push @{ $capture->{cleanup_errors} }, $@ if !$waited;
    }
    if ( !$drained ) {
        warn "capture cleanup: $_\n" for @{ $capture->{cleanup_errors} };
        die $primary;    ## no critic (ErrorHandling::RequireCarping)
    }
    die join( "\n", @{ $capture->{cleanup_errors} } ) . "\n" if !defined $status;
    return {
        exit           => $status >> 8,
        signal         => $status & 127,
        stdout         => $bytes->{stdout},
        stderr         => $bytes->{stderr},
        overflowed     => $bytes->{overflowed},
        timed_out      => $bytes->{timed_out},
        cleanup_errors => $capture->{cleanup_errors},
    };
}

sub capture_owned_process {
    my (%arg) = @_;
    die "capture code is required\n"            if ref $arg{code} ne 'CODE';
    die "a positive output limit is required\n" if !$arg{output_limit} || $arg{output_limit} <= 0;
    die "a positive timeout is required\n"      if !$arg{timeout}      || $arg{timeout} <= 0;
    die "signal_when must be code\n"            if defined $arg{signal_when} && ref $arg{signal_when} ne 'CODE';
    my $capture = _start( \%arg );
    my ( $result, $error );
    my $finished = eval {
        $result = _finish( $capture, \%arg );
        1;
    };
    $error = $@                       if !$finished;
    delete $ACTIVE{ $capture->{pid} } if $capture->{reaped};
    die $error                        if !$finished;           ## no critic (ErrorHandling::RequireCarping)
    return $result;
}

sub _cleanup_active {
    for my $pid ( sort { $a <=> $b } keys %ACTIVE ) {
        my $active = $ACTIVE{$pid};
        next if $active->{owner} != $$;
        my $capture = $active->{capture};
        my $stop    = $capture->{starting} ? \&_stop_starting : \&_stop;
        eval { _restore_start_signals($capture); 1 }
          or push @{ $capture->{cleanup_errors} }, "restore interrupted capture: $@";
        eval { $stop->($capture); 1 }
          or push @{ $capture->{cleanup_errors} }, "stop interrupted capture: $@";
        my @startup = $capture->{startup_handles} ? @{ $capture->{startup_handles} } : ();
        _close_capture( $capture->{cleanup_errors}, @startup, @{$capture}{qw(output errors)} );

        if ( !$capture->{reaped} ) {
            my $waited = eval {
                $capture->{status} = _wait_child( $capture->{pid} );
                $capture->{reaped} = 1;
                1;
            };
            push @{ $capture->{cleanup_errors} }, $@ if !$waited;
        }
        warn "capture cleanup: $_\n" for @{ $capture->{cleanup_errors} };
        delete $ACTIVE{$pid};
    }
    return;
}

END {
    my $status = $?;
    _cleanup_active();
    $? = $status;    ## no critic (Variables::RequireLocalizedPunctuationVars)
}

1;

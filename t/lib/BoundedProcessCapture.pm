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

our @EXPORT_OK = qw(capture_owned_process);
our $DELIVER   = sub { return CORE::kill $_[0], $_[1] };

sub _owned_group_target {
    my ( $pid, $ready, $reaped ) = @_;
    return if !$ready || $reaped || $pid < 2 || $pid > POSIX::INT_MAX();
    return -$pid;
}

sub _confirm_owned {
    my ($ready) = @_;
    while (1) {
        my $read = sysread $ready, my $byte, 1;
        next                               if !defined $read && $! == Errno::EINTR();
        die "read capture ownership: $!\n" if !defined $read;
        close $ready or die "close capture ownership: $!\n";
        return $read == 1 && $byte eq q{.} ? 1 : 0;
    }
    return;
}

sub _drain {
    my ( $output, $errors, $limit, $timeout, $stop ) = @_;
    my $ready      = IO::Select->new( $output, $errors );
    my %stream     = ( fileno($output) => 'stdout', fileno($errors) => 'stderr' );
    my %bytes      = ( stdout          => q{},      stderr          => q{} );
    my $remaining  = $limit;
    my $overflowed = 0;
    my $timed_out  = 0;
    my $deadline   = Time::HiRes::time() + $timeout;

    while ( $ready->count ) {
        my $wait = defined $deadline ? $deadline - Time::HiRes::time() : undef;
        if ( defined $wait && $wait <= 0 ) {
            $timed_out = 1;
            $deadline  = undef;
            $stop->();
            next;
        }
        my @readable = defined $wait ? $ready->can_read($wait) : $ready->can_read;
        next if !@readable;
        for my $handle (@readable) {
            my $read = sysread $handle, my $chunk, 65_536;
            next                                     if !defined $read && $! == Errno::EINTR();
            die "read captured process output: $!\n" if !defined $read;
            if ( !$read ) {
                $ready->remove($handle);
                close $handle or die "close captured process output: $!\n";
                next;
            }
            my $kept = length($chunk) < $remaining ? length($chunk) : $remaining;
            $bytes{ $stream{ fileno($handle) } } .= substr $chunk, 0, $kept if $kept;
            $remaining -= $kept;
            if ( length($chunk) > $kept && !$overflowed ) {
                $overflowed = 1;
                $stop->();
            }
        }
    }
    $bytes{overflowed} = $overflowed;
    $bytes{timed_out}  = $timed_out;
    return \%bytes;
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

sub capture_owned_process {
    my (%arg) = @_;
    die "capture code is required\n"            if ref $arg{code} ne 'CODE';
    die "a positive output limit is required\n" if !$arg{output_limit} || $arg{output_limit} <= 0;
    die "a positive timeout is required\n"      if !$arg{timeout}      || $arg{timeout} <= 0;

    pipe my $output, my $output_writer or die "create output pipe: $!\n";
    pipe my $errors, my $error_writer  or die "create error pipe: $!\n";
    pipe my $ready,  my $ready_writer  or die "create ownership pipe: $!\n";
    my $pid = fork;
    die "fork capture child: $!\n" if !defined $pid;
    if ( !$pid ) {
        _become_child(
            {
                arg           => \%arg,
                output        => $output,
                output_writer => $output_writer,
                errors        => $errors,
                error_writer  => $error_writer,
                ready         => $ready,
                ready_writer  => $ready_writer,
            }
        );
    }

    close $ready_writer or die "close ownership writer: $!\n";
    my $owned = _confirm_owned($ready);
    close $output_writer or die "close output writer: $!\n";
    close $error_writer  or die "close error writer: $!\n";
    binmode $output;
    binmode $errors;
    my $reaped  = 0;
    my $stopped = 0;
    my $stop    = sub {
        return if $stopped;
        $stopped = 1;
        my $target = _owned_group_target( $pid, $owned, $reaped );
        return if !defined $target;
        $DELIVER->( 'KILL', $target );
        return;
    };
    my $bytes  = _drain( $output, $errors, $arg{output_limit}, $arg{timeout}, $stop );
    my $status = _wait_child($pid);
    $reaped = 1;
    return {
        exit           => $status >> 8,
        signal         => $status & 127,
        stdout         => $bytes->{stdout},
        stderr         => $bytes->{stderr},
        overflowed     => $bytes->{overflowed},
        timed_out      => $bytes->{timed_out},
        cleanup_errors => [],
    };
}

1;

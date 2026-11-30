package BoundedProcessCapture;
use strict;
use warnings;
use Errno ();
use Exporter 'import';
use File::Spec ();
use IO::Handle ();
use IO::Select ();
use POSIX      ();

our @EXPORT_OK = qw(capture_owned_process);

sub _drain {
    my ( $output, $errors, $limit ) = @_;
    my $ready      = IO::Select->new( $output, $errors );
    my %stream     = ( fileno($output) => 'stdout', fileno($errors) => 'stderr' );
    my %bytes      = ( stdout          => q{},      stderr          => q{} );
    my $remaining  = $limit;
    my $overflowed = 0;
    while ( $ready->count ) {
        for my $handle ( $ready->can_read ) {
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
            $overflowed = 1 if length($chunk) > $kept;
        }
    }
    $bytes{overflowed} = $overflowed;
    return \%bytes;
}

sub _become_child {
    my ( $arg, $output, $output_writer, $errors, $error_writer ) = @_;
    my $session = POSIX::setsid();
    POSIX::_exit(125) if !defined $session || $session != $$ || getpgrp(0) != $$;
    close $output;
    close $errors;
    open STDIN,  '<',  File::Spec->devnull or POSIX::_exit(125);
    open STDOUT, '>&', $output_writer      or POSIX::_exit(125);
    open STDERR, '>&', $error_writer       or POSIX::_exit(125);
    close $output_writer;
    close $error_writer;
    binmode STDOUT;
    binmode STDERR;
    STDOUT->autoflush(1);
    STDERR->autoflush(1);
    my $status = eval { $arg->{code}->() };

    if ($@) {
        print STDERR $@;
        POSIX::_exit(125);
    }
    POSIX::_exit( defined $status ? $status : 125 );
    return;
}

sub capture_owned_process {
    my (%arg) = @_;
    die "capture code is required\n"            if ref $arg{code} ne 'CODE';
    die "a positive output limit is required\n" if !$arg{output_limit} || $arg{output_limit} <= 0;
    die "a positive timeout is required\n"      if !$arg{timeout}      || $arg{timeout} <= 0;

    pipe my $output, my $output_writer or die "create output pipe: $!\n";
    pipe my $errors, my $error_writer  or die "create error pipe: $!\n";
    my $pid = fork;
    die "fork capture child: $!\n" if !defined $pid;
    if ( !$pid ) {
        _become_child( \%arg, $output, $output_writer, $errors, $error_writer );
    }

    close $output_writer or die "close output writer: $!\n";
    close $error_writer  or die "close error writer: $!\n";
    binmode $output;
    binmode $errors;
    my $bytes = _drain( $output, $errors, $arg{output_limit} );
    waitpid( $pid, 0 ) == $pid or die "wait for capture child: $!\n";
    my $status = $?;
    return {
        exit           => $status >> 8,
        signal         => $status & 127,
        stdout         => $bytes->{stdout},
        stderr         => $bytes->{stderr},
        overflowed     => $bytes->{overflowed},
        timed_out      => 0,
        cleanup_errors => [],
    };
}

1;

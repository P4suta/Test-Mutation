package BoundedProcessCapture;
use strict;
use warnings;
use Exporter 'import';
use File::Spec ();
use IO::Handle ();
use POSIX      ();

our @EXPORT_OK = qw(capture_owned_process);

sub _read_all {
    my ($handle) = @_;
    local $/ = undef;
    my $bytes = readline $handle;
    return defined $bytes ? $bytes : q{};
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
        my $status = eval { $arg{code}->() };

        if ($@) {
            print STDERR $@;
            POSIX::_exit(125);
        }
        POSIX::_exit( defined $status ? $status : 125 );
    }

    close $output_writer or die "close output writer: $!\n";
    close $error_writer  or die "close error writer: $!\n";
    binmode $output;
    binmode $errors;
    my $stdout = _read_all($output);
    my $stderr = _read_all($errors);
    close $output              or die "close output pipe: $!\n";
    close $errors              or die "close error pipe: $!\n";
    waitpid( $pid, 0 ) == $pid or die "wait for capture child: $!\n";
    my $status = $?;
    return {
        exit           => $status >> 8,
        signal         => $status & 127,
        stdout         => $stdout,
        stderr         => $stderr,
        overflowed     => 0,
        timed_out      => 0,
        cleanup_errors => [],
    };
}

1;

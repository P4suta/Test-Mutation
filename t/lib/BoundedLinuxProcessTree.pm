package BoundedLinuxProcessTree;
use strict;
use warnings;
use Config qw(%Config);
use Errno  ();
use Exporter 'import';
use POSIX       ();
use Time::HiRes ();

our @EXPORT_OK = qw(adopt_descendants reap_descendants_until);

my %CALLS               = ( x86_64 => [ 157, 247 ], aarch64 => [ 167, 95 ] );
my $SET_CHILD_SUBREAPER = 36;
my $GET_CHILD_SUBREAPER = 37;

sub _remaining {
    my ($deadline) = @_;
    return if !defined $deadline;
    my $remaining = $deadline - Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() );
    die "capture descendant cleanup deadline expired\n" if $remaining <= 0;
    return $remaining;
}

sub _calls {
    return if $^O ne 'linux' || $Config{ptrsize} != 8 || $Config{longsize} != 8 || $Config{intsize} != 4;
    my ($cpu) = split /-/, $Config{archname};
    return $CALLS{$cpu};
}

sub _read_proc {
    my ( $path, $deadline ) = @_;
    open my $handle, '<:raw', $path or return;
    my $text = q{};
    while (1) {
        _remaining($deadline);
        my $count = sysread $handle, my $chunk, 8192;
        next   if !defined $count && $! == Errno::EINTR();
        return if !defined $count;
        last   if !$count;
        $text .= $chunk;
    }
    return if !close $handle;
    return $text;
}

sub _children {
    my ($deadline) = @_;
    my $status = _read_proc( '/proc/self/status', $deadline );
    return if !defined $status || $status !~ /^NStgid:[ \t]+\Q$$\E[ \t]*$/m;
    my $raw = _read_proc( "/proc/self/task/$$/children", $deadline );
    return if !defined $raw;
    my @pids = split ' ', $raw;
    for my $pid (@pids) {
        _remaining($deadline);
        return if $pid !~ /\A[1-9][0-9]*\z/ || $pid == $$ || $pid > POSIX::INT_MAX();
    }
    return \@pids;
}

sub adopt_descendants {
    my $calls = _calls();
    return 0 if !$calls || !defined _children();
    my $prctl = $calls->[0];
    return 0 if syscall( $prctl, $SET_CHILD_SUBREAPER, 1, 0, 0, 0 ) != 0;
    my $active = pack 'i', 0;
    return 1 if syscall( $prctl, $GET_CHILD_SUBREAPER, $active, 0, 0, 0 ) == 0 && unpack( 'i', $active ) == 1;
    syscall( $prctl, $SET_CHILD_SUBREAPER, 0, 0, 0, 0 ) == 0 or die "disable capture child subreaper: $!\n";
    return 0;
}

sub _reap_exited {
    my ($deadline) = @_;
    while (1) {
        _remaining($deadline);
        my $waited = waitpid -1, POSIX::WNOHANG();
        return 1                             if $waited < 0 && $! == Errno::ECHILD();
        next                                 if $waited > 0;
        next                                 if $waited < 0 && $! == Errno::EINTR();
        die "reap captured descendant: $!\n" if $waited < 0;
        return 0;
    }
    return;
}

sub reap_descendants_until {
    my ( $deadline, $accumulator ) = @_;
    die "invalid descendant cleanup signal accumulator\n"
      if defined $accumulator && ref $accumulator ne 'SCALAR';
    my $signals = defined $accumulator ? ${$accumulator} : 0;
    while (1) {
        return $signals if _reap_exited($deadline);
        my $children = _children($deadline);
        die "observe captured descendants\n" if !defined $children || !@$children;
        for my $pid (@$children) {
            _remaining($deadline);
            local $! = 0;
            my $sent = CORE::kill 'KILL', $pid;
            die "stop captured descendant $pid: $!\n" if !$sent && $! != Errno::ESRCH();
            if ($sent) {
                ++$signals;
                ${$accumulator} = $signals if defined $accumulator;
            }
        }
        my $remaining = _remaining($deadline);
        Time::HiRes::sleep( $remaining < 0.005 ? $remaining : 0.005 );
    }
    return;
}

1;

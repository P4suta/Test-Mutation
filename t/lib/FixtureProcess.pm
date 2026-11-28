package FixtureProcess;
use v5.36;
use Exporter 'import';
use POSIX ();

our @EXPORT_OK = qw(has_exited read_pid release_script);

sub read_pid ($path) {
    open my $in, '<:raw', $path or die "read $path: $!";
    my $record = do { local $/ = undef; readline $in };
    close $in or die "close $path: $!";
    my ($pid) = ( $record // q{} ) =~ /\A([1-9][0-9]*)(?:\r?\n)?\z/;
    die "invalid child PID in $path" if !defined $pid || $pid < 2 || $pid > POSIX::INT_MAX();
    return 0 + $pid;
}

sub release_script ( $script, $record = 'child' ) {
    read_pid("$script.$record");
    unlink $script or die "release $script: $!";
    return;
}

sub has_exited ($pid) {
    die 'invalid fixture PID' if !defined $pid || $pid !~ /\A[0-9]+\z/ || $pid < 2 || $pid > POSIX::INT_MAX();
    if ( $^O eq 'MSWin32' ) {
        require Win32::Process;
        return 1 unless Win32::Process::Open( my $process, $pid, 0 );
        return $process->Wait(0);
    }
    return 1 if !kill 0, $pid;
    return qx{ps -o stat= -p $pid 2>/dev/null} =~ /\A\s*Z/ ? 1 : 0;
}

1;

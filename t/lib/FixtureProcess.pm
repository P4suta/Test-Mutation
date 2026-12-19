package FixtureProcess;
use v5.36;
use Exporter 'import';
use File::Spec ();
use POSIX      ();

our @EXPORT_OK = qw(deliver_signal has_exited observe_exit read_pid release_script);

sub _specific_pid ( $pid, $source ) {
    die "invalid child PID in $source"
      if !defined $pid || $pid !~ /\A[1-9][0-9]*\z/ || $pid < 2 || $pid > POSIX::INT_MAX();
    return 0 + $pid;
}

sub deliver_signal ($signal) {
    return $SIG{$signal}->($signal) if $^O eq 'MSWin32';
    return kill $signal, _specific_pid( $$, 'the running interpreter' );
}

sub read_pid ($path) {
    open my $in, '<:raw', $path or die "read $path: $!";
    my $record = do { local $/ = undef; readline $in };
    close $in or die "close $path: $!";
    $record =~ s/\r?\n\z// if defined $record;
    return _specific_pid( $record, $path );
}

sub release_script ( $script, $record = 'child' ) {
    read_pid("$script.$record");
    unlink $script or die "release $script: $!";
    return;
}

sub _wait_handle ($pid) {
    require Win32::Process;
    return unless Win32::Process::Open( my $process, $pid, 0 );
    return sub ($millis) { return $process->Wait($millis) };
}

sub observe_exit ($path) {
    my $pid  = read_pid($path);
    my $wait = _wait_handle($pid) or die "open observed process $pid: $^E";
    return $wait;
}

sub has_exited ($record) {
    my $pid = _specific_pid( $record, 'the measured fixture' );
    if ( $^O eq 'MSWin32' ) {
        my $wait = _wait_handle($pid);
        return $wait ? $wait->(0) : 1;
    }
    return 1 if !kill 0, $pid;
    my $null = File::Spec->devnull;
    return qx{ps -o stat= -p $pid 2>"$null"} =~ /\A\s*Z/ ? 1 : 0;
}

1;

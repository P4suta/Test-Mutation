package FixtureProcess;
use v5.36;
use Exporter 'import';
use POSIX ();

our @EXPORT_OK = qw(read_pid release_script);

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

1;
